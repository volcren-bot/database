SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION scripts.valid_manifest (
  manifest jsonb
)
  RETURNS boolean
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
DECLARE
  v_goals jsonb := COALESCE(manifest -> 'goals', '[]'::jsonb);
  v_settings jsonb := manifest -> 'settings';
  v_goal jsonb;
  v_field jsonb;
BEGIN
  IF manifest IS NULL THEN
    RETURN true;
  END IF;

  IF jsonb_typeof(manifest) <> 'object' OR octet_length(manifest::text) > 524288 THEN
    RETURN false;
  END IF;

  IF EXISTS (SELECT 1 FROM jsonb_object_keys(manifest) k WHERE k NOT IN ('queueable', 'goals', 'settings', 'finish_grace_minutes', 'auto_forward')) THEN
    RETURN false;
  END IF;

  IF manifest ? 'queueable' AND jsonb_typeof(manifest -> 'queueable') <> 'boolean' THEN
    RETURN false;
  END IF;

  IF manifest ? 'auto_forward' AND jsonb_typeof(manifest -> 'auto_forward') <> 'boolean' THEN
    RETURN false;
  END IF;

  IF manifest ? 'finish_grace_minutes' THEN
    IF jsonb_typeof(manifest -> 'finish_grace_minutes') <> 'number' THEN
      RETURN false;
    END IF;

    IF (manifest ->> 'finish_grace_minutes')::numeric NOT BETWEEN 1 AND 120
       OR (manifest ->> 'finish_grace_minutes')::numeric % 1 <> 0 THEN
      RETURN false;
    END IF;
  END IF;

  IF jsonb_typeof(v_goals) <> 'array' THEN
    RETURN false;
  END IF;

  IF jsonb_array_length(v_goals) > 16 THEN
    RETURN false;
  END IF;

  FOR v_goal IN SELECT * FROM jsonb_array_elements(v_goals) LOOP
    IF jsonb_typeof(v_goal) <> 'object' THEN
      RETURN false;
    END IF;

    IF (SELECT count(*) FROM jsonb_object_keys(v_goal)) <> 2
       OR jsonb_typeof(v_goal -> 'id') IS DISTINCT FROM 'string'
       OR jsonb_typeof(v_goal -> 'label') IS DISTINCT FROM 'string'
       OR v_goal ->> 'id' !~ '^[a-z][a-z0-9_]{0,31}$'
       OR char_length(v_goal ->> 'label') NOT BETWEEN 1 AND 64 THEN
      RETURN false;
    END IF;
  END LOOP;

  IF (SELECT count(DISTINCT g ->> 'id') FROM jsonb_array_elements(v_goals) g) <> jsonb_array_length(v_goals) THEN
    RETURN false;
  END IF;

  IF v_settings IS NOT NULL THEN
    IF jsonb_typeof(v_settings) <> 'object' OR jsonb_typeof(v_settings -> 'fields') IS DISTINCT FROM 'array' THEN
      RETURN false;
    END IF;

    IF jsonb_array_length(v_settings -> 'fields') > 1000 THEN
      RETURN false;
    END IF;

    FOR v_field IN SELECT * FROM jsonb_array_elements(v_settings -> 'fields') LOOP
      IF jsonb_typeof(v_field) <> 'object' THEN
        RETURN false;
      END IF;
    END LOOP;
  END IF;

  RETURN true;
END;
$function$;
