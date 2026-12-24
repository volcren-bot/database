SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION feedback.script_scores()
  RETURNS TABLE (
    script_id uuid,
    title     text,
    url       text,
    count     bigint,
    average   numeric
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT s.id, s.title, s.url, count(f.score), round(avg(f.score), 2)
  FROM scripts.scripts s
  LEFT JOIN feedback.scores f ON f.script_id = s.id
  GROUP BY s.id, s.title, s.url;
$function$;

REVOKE ALL ON FUNCTION "feedback"."script_scores"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."script_scores"() TO "postgres", "service_role";
