ALTER POLICY "SELECT for AUTHOR" ON "scripts"."versions"
  USING (
    scripts.is_author(profiles.uid(), id)
    OR profiles.min_role(profiles.uid(), 'moderator'::profiles.roles)
    OR (profiles.min_role(profiles.uid(), 'tester'::profiles.roles) AND scripts.can_view(profiles.uid(), id))
  );

ALTER POLICY "scripts SELECT for author" ON "storage"."objects"
  USING (
    bucket_id = 'scripts'::text
    AND (
      scripts.is_object_author(profiles.uid(), name)
      OR profiles.min_role(profiles.uid(), 'moderator'::profiles.roles)
      OR (
        profiles.min_role(profiles.uid(), 'tester'::profiles.roles)
        AND scripts.can_view(profiles.uid(), scripts.safe_uuid(split_part(name, '/'::text, 1)))
      )
    )
  );

DROP FUNCTION "scripts"."is_reviewable"(uuid);
