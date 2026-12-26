CREATE OR REPLACE FUNCTION "scripts"."can_read_code"("script_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT COALESCE((
    SELECT CASE
      WHEN p.author = v.id OR v.role >= 'moderator'::profiles.roles THEN true
      WHEN v.role < 'tester'::profiles.roles THEN false
      WHEN v.role = 'scripter'::profiles.roles AND m.type = 'premium'::scripts.type THEN false
      ELSE scripts.can_view(v.id, p.id)
    END
    FROM scripts.protected p
    JOIN scripts.metadata m ON m.id = p.id
    JOIN profiles.profiles v ON v.id = auth.uid()
    WHERE p.id = script_id
  ), false);
$$;

REVOKE ALL ON FUNCTION "scripts"."can_read_code"("script_id" "uuid") FROM PUBLIC, "anon";
GRANT EXECUTE ON FUNCTION "scripts"."can_read_code"("script_id" "uuid") TO "authenticated", "service_role";

ALTER POLICY "SELECT for AUTHOR" ON "scripts"."versions"
  USING (scripts.can_read_code(id));

ALTER POLICY "scripts SELECT for author" ON "storage"."objects"
  USING (
    bucket_id = 'scripts'::text
    AND scripts.can_read_code(scripts.safe_uuid(split_part(name, '/'::text, 1)))
  );

DROP FUNCTION "scripts"."is_object_author"(uuid, text);
