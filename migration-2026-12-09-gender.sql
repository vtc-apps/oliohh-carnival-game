-- Migration 2026-12-09: gender on the details screen; challenge prize
-- depends on it (male: push-ups; female / other: reel or pic).
BEGIN;
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS gender text CHECK (gender IN ('male', 'female', 'other'));

CREATE OR REPLACE FUNCTION public.carnival_prize_weight(p_prize_id text, p_gender text)
RETURNS int
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN p.group_id IS DISTINCT FROM 'challenge' OR p_gender IS NULL THEN p.weight
    WHEN p_gender = 'male' THEN
      CASE WHEN p.id = 'pushups_packet'
           THEN (SELECT coalesce(sum(x.weight), 0) FROM carnival_prizes x WHERE x.group_id = 'challenge' AND x.active)::int
           ELSE 0 END
    ELSE
      CASE WHEN p.id = 'pushups_packet' THEN 0
           ELSE p.weight + coalesce((SELECT x.weight FROM carnival_prizes x WHERE x.id = 'pushups_packet' AND x.active), 0)
                         / greatest(1, (SELECT count(*) FROM carnival_prizes x
                                         WHERE x.group_id = 'challenge' AND x.active AND x.id <> 'pushups_packet'))::int
           END
  END
  FROM carnival_prizes p WHERE p.id = p_prize_id;
$$;
REVOKE ALL ON FUNCTION public.carnival_prize_weight(text, text) FROM PUBLIC, authenticated, anonymous;

CREATE OR REPLACE FUNCTION public.carnival_claim_spin(p_full_name text, p_phone text, p_device_id text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid     text := auth.user_id();
  v_email   text;
  v_name    text := btrim(regexp_replace(coalesce(p_full_name, ''), '\s+', ' ', 'g'));
  v_phone   text := carnival_normalize_phone(p_phone);
  v_device  text := CASE WHEN p_device_id ~ '^[0-9a-f-]{36}$' THEN p_device_id END;
  v_total   bigint;
  v_pick    double precision;
  v_prize   carnival_prizes%ROWTYPE;
  v_gender  text;
  v_pick_id text;
  v_coupon  text;
  v_try     int := 0;
  r         carnival_spins%ROWTYPE;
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

  -- Serialise concurrent requests for the same account and phone
  -- (double taps, two tabs) so only one can ever reach the draw.
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_user:' || v_uid, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_phone:' || v_phone, 0));
  IF v_device IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('carnival_device:' || v_device, 0));
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE user_id = v_uid;
  IF FOUND THEN
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' || jsonb_build_object('status', 'already_spun');
  END IF;

  -- One spin per device: another account already spun on this browser.
  IF v_device IS NOT NULL THEN
    SELECT * INTO r FROM carnival_spins WHERE device_id = v_device ORDER BY created_at LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'status',      'device_used',
        'prize_id',    r.prize_id,
        'prize_label', r.prize_label,
        'coupon_code', carnival_mask_coupon(r.coupon_code),
        'redeemed',    r.redeemed
      );
    END IF;
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE phone = v_phone;
  IF FOUND THEN
    RETURN jsonb_build_object(
      'status',      'phone_taken',
      'phone',       v_phone,
      'prize_id',    r.prize_id,
      'prize_label', r.prize_label,
      'coupon_code', carnival_mask_coupon(r.coupon_code),
      'redeemed',    r.redeemed
    );
  END IF;

  -- Best-effort: record the sign-in email for the booth (Neon Auth
  -- stores users in neon_auth."user"). Ignored if unavailable.
  BEGIN
    EXECUTE 'SELECT email FROM neon_auth."user" WHERE id::text = $1' INTO v_email USING v_uid;
  EXCEPTION WHEN OTHERS THEN
    v_email := NULL;
  END;

  -- Lock in-stock prize rows so two concurrent winners can't both take
  -- the last unit of a limited prize.
  -- Serialise draws so stock and daily caps can't be overshot.
  PERFORM 1 FROM carnival_prize_groups ORDER BY id FOR UPDATE;
  PERFORM 1 FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
   ORDER BY id
   FOR UPDATE;

  SELECT gender INTO v_gender FROM carnival_players WHERE user_id = v_uid;

  SELECT coalesce(sum(carnival_prize_weight(id, v_gender)), 0) INTO v_total
    FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
     AND (group_id IS NULL OR carnival_group_open(group_id));
  IF v_total = 0 THEN
    RAISE EXCEPTION 'NO_PRIZES_LEFT' USING ERRCODE = 'P0001';
  END IF;

  v_pick := carnival_secure_random() * v_total;

  SELECT p.id INTO v_pick_id
    FROM (
      SELECT cp.id,
             sum(carnival_prize_weight(cp.id, v_gender)) OVER (ORDER BY cp.sort_order, cp.id) AS cum
        FROM carnival_prizes cp
       WHERE cp.active AND cp.weight > 0 AND (cp.remaining IS NULL OR cp.remaining > 0)
         AND (cp.group_id IS NULL OR carnival_group_open(cp.group_id))
    ) p
   WHERE p.cum > v_pick
   ORDER BY p.cum
   LIMIT 1;
  SELECT * INTO v_prize FROM carnival_prizes WHERE id = v_pick_id;

  UPDATE carnival_prizes
     SET remaining = remaining - 1, updated_at = now()
   WHERE id = v_prize.id AND remaining IS NOT NULL;

  LOOP
    v_try := v_try + 1;
    v_coupon := NULL;
    -- Prizes whose group has a code pool (10% off) get the first free pool code.
    IF v_prize.group_id IS NOT NULL AND EXISTS (SELECT 1 FROM carnival_coupon_pool c WHERE c.group_id = v_prize.group_id) THEN
      SELECT c.code INTO v_coupon FROM carnival_coupon_pool c
       WHERE c.group_id = v_prize.group_id
         AND NOT EXISTS (SELECT 1 FROM carnival_spins s WHERE s.coupon_code = c.code)
       ORDER BY c.seq LIMIT 1;
      IF v_coupon IS NULL THEN
        RAISE EXCEPTION 'NO_PRIZES_LEFT' USING ERRCODE = 'P0001';
      END IF;
    END IF;
    v_coupon := coalesce(v_coupon, carnival_random_coupon());
    BEGIN
      INSERT INTO carnival_spins (user_id, email, full_name, phone, prize_id, prize_label, coupon_code, device_id)
      VALUES (v_uid, v_email, v_name, v_phone, v_prize.id, v_prize.label, v_coupon, v_device)
      RETURNING * INTO r;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      -- user_id/phone can't collide here (checked under lock above), so
      -- this is a coupon collision: try another code.
      IF v_try >= 10 THEN
        RAISE EXCEPTION 'COUPON_GENERATION_FAILED' USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' || jsonb_build_object('status', 'won');
END;
$$;
REVOKE ALL ON FUNCTION public.carnival_claim_spin(text, text, text) FROM PUBLIC, anonymous;
GRANT EXECUTE ON FUNCTION public.carnival_claim_spin(text, text, text) TO authenticated;

DROP FUNCTION IF EXISTS public.carnival_register(text, text, text, boolean);
CREATE OR REPLACE FUNCTION public.carnival_register(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                   p_marketing_consent boolean DEFAULT NULL,
                                                   p_gender text DEFAULT NULL)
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
  v_gender text := CASE WHEN lower(p_gender) IN ('male', 'female', 'other') THEN lower(p_gender) END;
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

  INSERT INTO carnival_players (user_id, email, full_name, phone, device_id, marketing_consent, consent_at, gender)
  VALUES (v_uid, v_email, v_name, v_phone, v_device, coalesce(p_marketing_consent, false),
          CASE WHEN p_marketing_consent THEN now() END, v_gender)
  ON CONFLICT (user_id) DO UPDATE
    SET full_name = EXCLUDED.full_name, phone = EXCLUDED.phone,
        email = coalesce(EXCLUDED.email, carnival_players.email),
        device_id = coalesce(EXCLUDED.device_id, carnival_players.device_id),
        marketing_consent = coalesce(p_marketing_consent, carnival_players.marketing_consent),
        gender = coalesce(v_gender, carnival_players.gender),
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
REVOKE ALL ON FUNCTION public.carnival_register(text, text, text, boolean, text) FROM PUBLIC, anonymous;
GRANT EXECUTE ON FUNCTION public.carnival_register(text, text, text, boolean, text) TO authenticated;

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
    'event_start', (SELECT event_start FROM carnival_settings WHERE id = 1),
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
               'offers_ok', coalesce(pl.marketing_consent, false), 'consent_at', pl.consent_at, 'gender', pl.gender)
             ORDER BY s.created_at DESC)
        FROM (SELECT * FROM carnival_spins ORDER BY created_at DESC LIMIT 5000) s
        LEFT JOIN carnival_prizes p ON p.id = s.prize_id
        LEFT JOIN carnival_players pl ON pl.user_id = s.user_id), '[]'::jsonb),
    'waiting', coalesce((
      SELECT jsonb_agg(jsonb_build_object('full_name', pl.full_name, 'phone', pl.phone,
                                          'email', pl.email, 'created_at', pl.created_at,
                                          'offers_ok', pl.marketing_consent, 'consent_at', pl.consent_at,
                                          'gender', pl.gender)
             ORDER BY pl.created_at DESC)
        FROM (SELECT * FROM carnival_players pl0
               WHERE NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.user_id = pl0.user_id)
               ORDER BY created_at DESC LIMIT 2000) pl), '[]'::jsonb)
  );
END;
$$;
REVOKE ALL ON FUNCTION public.carnival_dashboard_data() FROM PUBLIC, authenticated, anonymous;
COMMIT;
