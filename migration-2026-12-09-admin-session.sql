-- Admin dashboard: 7-day sliding login (was 12 hours fixed)
CREATE OR REPLACE FUNCTION public.carnival_admin_dashboard(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_hash text;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  v_hash := encode(digest(p_token, 'sha256'), 'hex');
  -- Sliding login: stays valid for 7 days after the dashboard was last open.
  UPDATE carnival_admin_sessions SET expires_at = now() + interval '7 days'
   WHERE token_hash = v_hash AND expires_at > now() AND expires_at < now() + interval '6 days 23 hours';
  IF NOT EXISTS (SELECT 1 FROM carnival_admin_sessions WHERE token_hash = v_hash AND expires_at > now()) THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  RETURN carnival_dashboard_data();
END;
$$;

UPDATE public.carnival_admin_sessions SET expires_at = now() + interval '7 days' WHERE expires_at > now();

-- carnival_admin_login: session length changed from 12 hours to 7 days (see schema.sql).
