DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM stats.website WHERE total > 0)
    OR EXISTS (SELECT 1 FROM stats.website_monthly)
    OR EXISTS (SELECT 1 FROM scripts.bundles) THEN
    RAISE EXCEPTION 'stats.website, stats.website_monthly or scripts.bundles holds data';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION "scripts"."tr_scripts_post_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_role profiles.roles;
BEGIN
  INSERT INTO scripts.protected (id, author) VALUES (NEW.id, auth.uid());
  INSERT INTO scripts.metadata (id) VALUES (NEW.id);
  INSERT INTO stats.limits (id) VALUES (NEW.id);
  INSERT INTO stats.limits_custom (id) VALUES (NEW.id);
  INSERT INTO stats.values (id) VALUES (NEW.id);
  INSERT INTO stats.values_custom (id) VALUES (NEW.id);

  SELECT p.role INTO v_role FROM profiles.profiles p WHERE p.id = auth.uid();

  IF v_role < 'scripter'::profiles.roles THEN
    -- Concurrent inserts of one author queue here, so each counts the others' scripts
    PERFORM pg_advisory_xact_lock(hashtext('scripts.community.' || auth.uid()::text));

    IF (SELECT count(*) FROM scripts.protected p WHERE p.author = auth.uid()) > (SELECT c.max_community_scripts FROM scripts.config c) THEN
      RAISE EXCEPTION 'community script limit reached' USING ERRCODE = 'check_violation';
    END IF;

    UPDATE profiles.profiles p SET role = 'contributor'::profiles.roles WHERE p.id = auth.uid() AND p.role = 'user'::profiles.roles;
  END IF;

  RETURN NEW;
END;
$$;

DROP TABLE "stats"."website";
DROP TABLE "stats"."website_monthly";
DROP TABLE "scripts"."bundles";

CREATE OR REPLACE FUNCTION "scripts"."storage_used"("author_id" "uuid", "reserve_pending" boolean DEFAULT true) RETURNS bigint
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT COALESCE(sum(
    CASE WHEN reserve_pending AND v.status = 'pending'::scripts.version_status THEN GREATEST(d.declared, r.stored) ELSE r.stored END
  ), 0)::bigint
  FROM scripts.protected p
  JOIN scripts.versions v ON v.id = p.id
  CROSS JOIN LATERAL (
    SELECT COALESCE(sum((o.metadata ->> 'size')::bigint), 0) AS stored
    FROM storage.objects o
    WHERE o.bucket_id = 'scripts'
      AND o.name COLLATE "C" >= v.id::text || '/' || lpad(v.revision::text, 9, '0') || '/'
      AND o.name COLLATE "C" < v.id::text || '/' || lpad(v.revision::text, 9, '0') || '0'
  ) r
  CROSS JOIN LATERAL (SELECT COALESCE(sum(z), 0) AS declared FROM unnest(v.sizes) z) d
  WHERE p.author = author_id;
$$;

DROP FUNCTION "profiles"."get_roles_enum"();
DROP FUNCTION "profiles"."get_user_id"("text", "text");
DROP FUNCTION "scripts"."get_revision"("uuid");
DROP FUNCTION "scripts"."is_premium"("uuid");
DROP FUNCTION "scripts"."is_stage"("uuid", "scripts"."stage");
DROP FUNCTION "scripts"."max_stage"("uuid", "scripts"."stage");
DROP FUNCTION "scripts"."min_stage"("uuid", "scripts"."stage");
DROP FUNCTION "stats"."online_count"();

SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = 'stats-refresh-totals';
DROP MATERIALIZED VIEW "stats"."totals";

DROP POLICY "assets INSERT for service_role" ON "storage"."objects";
DROP POLICY "assets UPDATE for service_role" ON "storage"."objects";
DROP POLICY "client INSERT for service_role" ON "storage"."objects";
DROP POLICY "client UPDATE for service_role" ON "storage"."objects";
