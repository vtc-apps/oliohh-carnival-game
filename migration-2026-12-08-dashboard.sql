-- Migration 2026-12-08b: staff dashboard + admin username/password login
CREATE OR REPLACE FUNCTION public.carnival_dashboard_data()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN jsonb_build_object(
    'status', 'ok',
    'generated_at', now(),
    'totals', (
      SELECT jsonb_build_object(
        'players',   (SELECT count(*) FROM carnival_players),
        'spins',     count(*),
        'winners',   count(*) FILTER (WHERE coalesce(p.is_win, true)),
        'redeemed',  count(*) FILTER (WHERE s.redeemed),
        'not_spun',  (SELECT count(*) FROM carnival_players pl
                       WHERE NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.user_id = pl.user_id)))
        FROM carnival_spins s LEFT JOIN carnival_prizes p ON p.id = s.prize_id),
    'prizes', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'id', p.id, 'label', p.label, 'weight', p.weight, 'active', p.active,
               'is_win', p.is_win, 'remaining', p.remaining,
               'given', (SELECT count(*) FROM carnival_spins s WHERE s.prize_id = p.id),
               'redeemed', (SELECT count(*) FROM carnival_spins s WHERE s.prize_id = p.id AND s.redeemed))
             ORDER BY p.active DESC, p.sort_order, p.id)
        FROM carnival_prizes p
       WHERE p.active OR EXISTS (SELECT 1 FROM carnival_spins s WHERE s.prize_id = p.id)), '[]'::jsonb),
    'spins', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'full_name', s.full_name, 'phone', s.phone, 'email', s.email,
               'prize_id', s.prize_id, 'prize_label', s.prize_label, 'coupon_code', s.coupon_code,
               'is_win', coalesce(p.is_win, true), 'redeemed', s.redeemed,
               'redeemed_at', s.redeemed_at, 'redeemed_by', s.redeemed_by, 'created_at', s.created_at)
             ORDER BY s.created_at DESC)
        FROM (SELECT * FROM carnival_spins ORDER BY created_at DESC LIMIT 5000) s
        LEFT JOIN carnival_prizes p ON p.id = s.prize_id), '[]'::jsonb),
    'waiting', coalesce((
      SELECT jsonb_agg(jsonb_build_object('full_name', pl.full_name, 'phone', pl.phone,
                                          'email', pl.email, 'created_at', pl.created_at)
             ORDER BY pl.created_at DESC)
        FROM (SELECT * FROM carnival_players pl0
               WHERE NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.user_id = pl0.user_id)
               ORDER BY created_at DESC LIMIT 2000) pl), '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_staff_dashboard(p_pin text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status text := carnival_check_staff_pin(p_pin);
BEGIN
  IF v_status <> 'ok' THEN
    RETURN jsonb_build_object('status', v_status);
  END IF;
  RETURN carnival_dashboard_data();
END;
$$;

CREATE TABLE IF NOT EXISTS public.carnival_admin_users (
  username    text PRIMARY KEY CHECK (username = lower(username)),
  pass_hash   text NOT NULL,
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.carnival_admin_sessions (
  token_hash  text PRIMARY KEY,
  username    text NOT NULL REFERENCES public.carnival_admin_users(username) ON DELETE CASCADE,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS public.carnival_admin_attempts (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  username      text NOT NULL,
  success       boolean NOT NULL,
  attempted_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS carnival_admin_attempts_idx ON public.carnival_admin_attempts (username, attempted_at DESC);

REVOKE ALL ON public.carnival_admin_users, public.carnival_admin_sessions, public.carnival_admin_attempts FROM PUBLIC, authenticated, anonymous;

ALTER TABLE public.carnival_admin_users    ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.carnival_admin_sessions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.carnival_admin_attempts ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.carnival_set_admin_password(p_username text, p_password text)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user text := lower(btrim(coalesce(p_username, '')));
BEGIN
  IF char_length(v_user) < 3 THEN RAISE EXCEPTION 'Username must be at least 3 characters'; END IF;
  IF p_password IS NULL OR char_length(p_password) < 8 THEN RAISE EXCEPTION 'Password must be at least 8 characters'; END IF;
  INSERT INTO carnival_admin_users (username, pass_hash, updated_at)
  VALUES (v_user, crypt(p_password, gen_salt('bf', 10)), now())
  ON CONFLICT (username) DO UPDATE SET pass_hash = EXCLUDED.pass_hash, updated_at = now();
  DELETE FROM carnival_admin_sessions WHERE username = v_user;   -- sign out everywhere
  DELETE FROM carnival_admin_attempts WHERE username = v_user;   -- clear lockout
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_admin_login(p_username text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user      text := lower(btrim(coalesce(p_username, '')));
  v_hash      text;
  v_failures  int;
  v_token     text;
  v_expires   timestamptz := now() + interval '12 hours';
BEGIN
  IF v_user = '' OR char_length(v_user) > 60 OR p_password IS NULL OR char_length(p_password) > 200 THEN
    RETURN jsonb_build_object('status', 'bad_login');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_admin:' || v_user, 0));

  SELECT count(*) INTO v_failures
    FROM carnival_admin_attempts
   WHERE username = v_user AND NOT success
     AND attempted_at > now() - interval '15 minutes'
     AND attempted_at > coalesce((SELECT max(attempted_at) FROM carnival_admin_attempts
                                   WHERE username = v_user AND success), '-infinity');
  IF v_failures >= 5 THEN
    RETURN jsonb_build_object('status', 'locked');
  END IF;

  SELECT pass_hash INTO v_hash FROM carnival_admin_users WHERE username = v_user;
  IF v_hash IS NULL OR crypt(p_password, v_hash) <> v_hash THEN
    INSERT INTO carnival_admin_attempts (username, success) VALUES (v_user, false);
    RETURN jsonb_build_object('status', 'bad_login', 'tries_left', greatest(0, 4 - v_failures));
  END IF;

  INSERT INTO carnival_admin_attempts (username, success) VALUES (v_user, true);
  DELETE FROM carnival_admin_sessions WHERE expires_at < now();
  DELETE FROM carnival_admin_attempts WHERE attempted_at < now() - interval '7 days';
  v_token := encode(gen_random_bytes(32), 'hex');
  INSERT INTO carnival_admin_sessions (token_hash, username, expires_at)
  VALUES (encode(digest(v_token, 'sha256'), 'hex'), v_user, v_expires);
  RETURN jsonb_build_object('status', 'ok', 'token', v_token, 'username', v_user, 'expires_at', v_expires);
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_admin_dashboard(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' OR NOT EXISTS (
       SELECT 1 FROM carnival_admin_sessions
        WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now()) THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  RETURN carnival_dashboard_data();
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_admin_logout(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_token ~ '^[0-9a-f]{64}$' THEN
    DELETE FROM carnival_admin_sessions WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex');
  END IF;
  RETURN jsonb_build_object('status', 'ok');
END;
$$;

REVOKE ALL ON FUNCTION public.carnival_dashboard_data() FROM PUBLIC, authenticated, anonymous;

REVOKE ALL ON FUNCTION public.carnival_set_admin_password(text, text) FROM PUBLIC, authenticated, anonymous;

REVOKE ALL ON FUNCTION public.carnival_admin_login(text, text) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.carnival_admin_dashboard(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.carnival_admin_logout(text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.carnival_admin_login(text, text) TO anonymous, authenticated;

GRANT EXECUTE ON FUNCTION public.carnival_admin_dashboard(text) TO anonymous, authenticated;

GRANT EXECUTE ON FUNCTION public.carnival_admin_logout(text) TO anonymous, authenticated;

-- Then set the login (do not commit the password):
--   SELECT public.carnival_set_admin_password('admin', '<password>');
