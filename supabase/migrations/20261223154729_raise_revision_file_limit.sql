-- A revision may hold up to 500 files, matching the webapp's MAX_FILES, since scripts with a module per obstacle ship about 200.

SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION scripts.valid_files (
  files text[]
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  SELECT cardinality(files) BETWEEN 1 AND 500
    AND cardinality(files) = (SELECT count(DISTINCT f) FROM unnest(files) f)
    AND NOT EXISTS (
      SELECT 1 FROM unnest(files) f
      WHERE f IS NULL
         OR char_length(f) > 200
         OR f !~ '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$'
         OR f ~ '(^|/)\.\.?(/|$)'
    );
$function$;
