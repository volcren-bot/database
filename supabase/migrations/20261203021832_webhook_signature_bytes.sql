SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.generate_hmac (
  secret_key text,
  message    text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  SELECT encode(extensions.hmac(convert_to(message, 'UTF8'), convert_to(secret_key, 'UTF8'), 'sha256'), 'base64');
$function$;
