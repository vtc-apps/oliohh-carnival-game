-- Migration 2026-12-09: sign in first, then name + mobile + optional
-- "send me future coupons and offers" consent tick.
BEGIN;
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS marketing_consent boolean NOT NULL DEFAULT false;
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS consent_at timestamptz;

DROP FUNCTION IF EXISTS public.carnival_register(text, text, text);
CREATE OR REPLACE FUNCTION public.carnival_register(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                   p_marketing_consent boolean DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid    text := auth.user_id();
  v_name   text := btrim(regexp_replace(coalesce(p_full_name, ''), '\s+', ' ', 'g'));
  v_phone  text := carnival_normalize_phone(p_phone);
  v_device text := CASE WHEN p_device_id ~ '^[0-9a-f-]{36}$' THEN p_device_id END;
  v_email  text;
  r        carnival_spins%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_SIGNED_IN' USING ERRCODE = '28000';
  END IF;
  IF char_length(v_name) < 2 OR char_length(v_name) > 80 THEN
    RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE = '22023';
  END IF;
  IF v_phone IS NULL THEN
    RAISE EXCEPTION 'INVALID_PHONE' USING ERRCODE = '22023';
  END IF;

  BEGIN
    EXECUTE 'SELECT email FROM neon_auth."user" WHERE id::text = $1' INTO v_email USING v_uid;
  EXCEPTION WHEN OTHERS THEN
    v_email := NULL;
  END;

  INSERT INTO carnival_players (user_id, email, full_name, phone, device_id, marketing_consent, consent_at)
  VALUES (v_uid, v_email, v_name, v_phone, v_device, coalesce(p_marketing_consent, false),
          CASE WHEN p_marketing_consent THEN now() END)
  ON CONFLICT (user_id) DO UPDATE
    SET full_name = EXCLUDED.full_name, phone = EXCLUDED.phone,
        email = coalesce(EXCLUDED.email, carnival_players.email),
        device_id = coalesce(EXCLUDED.device_id, carnival_players.device_id),
        marketing_consent = coalesce(p_marketing_consent, carnival_players.marketing_consent),
        consent_at = CASE WHEN p_marketing_consent IS NULL THEN carnival_players.consent_at
                          WHEN p_marketing_consent THEN coalesce(carnival_players.consent_at, now())
                          ELSE NULL END,
        updated_at = now();

  SELECT * INTO r FROM carnival_spins WHERE user_id = v_uid;
  IF FOUND THEN
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' || jsonb_build_object('status', 'already_spun');
  END IF;

  IF v_device IS NOT NULL THEN
    SELECT * INTO r FROM carnival_spins WHERE device_id = v_device ORDER BY created_at LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object('status', 'device_used', 'prize_id', r.prize_id, 'prize_label', r.prize_label,
                                'coupon_code', carnival_mask_coupon(r.coupon_code), 'redeemed', r.redeemed);
    END IF;
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE phone = v_phone;
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'phone_taken', 'phone', v_phone, 'prize_id', r.prize_id,
                              'prize_label', r.prize_label, 'coupon_code', carnival_mask_coupon(r.coupon_code),
                              'redeemed', r.redeemed);
  END IF;

  RETURN jsonb_build_object('status', 'ok', 'phone', v_phone, 'full_name', v_name);
END;
$$;

REVOKE ALL ON FUNCTION public.carnival_register(text, text, text, boolean) FROM PUBLIC, anonymous;
GRANT EXECUTE ON FUNCTION public.carnival_register(text, text, text, boolean) TO authenticated;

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
        'consented', (SELECT count(*) FROM carnival_players WHERE marketing_consent),
        'not_spun',  (SELECT count(*) FROM carnival_players pl
                       WHERE NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.user_id = pl.user_id)))
        FROM carnival_spins s LEFT JOIN carnival_prizes p ON p.id = s.prize_id),
    'today', (now() AT TIME ZONE 'Asia/Kolkata')::date,
    'codes', coalesce((
      SELECT jsonb_agg(jsonb_build_object('code', c.code, 'seq', c.seq,
               'full_name', s.full_name, 'phone', s.phone, 'redeemed', s.redeemed, 'assigned_at', s.created_at)
             ORDER BY c.seq)
        FROM carnival_coupon_pool c LEFT JOIN carnival_spins s ON s.coupon_code = c.code), '[]'::jsonb),
    'groups', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'id', g.id, 'label', g.label, 'daily_cap', g.daily_cap, 'total_cap', g.total_cap,
               'today', (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
                          WHERE p.group_id = g.id
                            AND s.created_at >= ((now() AT TIME ZONE 'Asia/Kolkata')::date)::timestamp AT TIME ZONE 'Asia/Kolkata'),
               'total', (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
                          WHERE p.group_id = g.id),
               'redeemed', (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
                          WHERE p.group_id = g.id AND s.redeemed))
             ORDER BY g.sort_order, g.id)
        FROM carnival_prize_groups g), '[]'::jsonb),
    'prizes', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'id', p.id, 'label', p.label, 'group_id', p.group_id, 'weight', p.weight, 'active', p.active,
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
               'redeemed_at', s.redeemed_at, 'redeemed_by', s.redeemed_by, 'created_at', s.created_at,
               'offers_ok', coalesce(pl.marketing_consent, false), 'consent_at', pl.consent_at)
             ORDER BY s.created_at DESC)
        FROM (SELECT * FROM carnival_spins ORDER BY created_at DESC LIMIT 5000) s
        LEFT JOIN carnival_prizes p ON p.id = s.prize_id
        LEFT JOIN carnival_players pl ON pl.user_id = s.user_id), '[]'::jsonb),
    'waiting', coalesce((
      SELECT jsonb_agg(jsonb_build_object('full_name', pl.full_name, 'phone', pl.phone,
                                          'email', pl.email, 'created_at', pl.created_at,
                                          'offers_ok', pl.marketing_consent, 'consent_at', pl.consent_at)
             ORDER BY pl.created_at DESC)
        FROM (SELECT * FROM carnival_players pl0
               WHERE NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.user_id = pl0.user_id)
               ORDER BY created_at DESC LIMIT 2000) pl), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.carnival_dashboard_data() FROM PUBLIC, authenticated, anonymous;
COMMIT;
