-- Migration 2026-12-08: details-first sign-up + one spin per device
-- Device marker: a random ID the browser keeps (localStorage + cookie).
-- Used to stop a second account from spinning on the same phone.
ALTER TABLE public.carnival_spins ADD COLUMN IF NOT EXISTS device_id text;
CREATE INDEX IF NOT EXISTS carnival_spins_device_idx ON public.carnival_spins (device_id) WHERE device_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.carnival_players (
  user_id     text PRIMARY KEY,
  email       text,
  full_name   text NOT NULL CHECK (char_length(full_name) BETWEEN 2 AND 80),
  phone       text NOT NULL CHECK (phone ~ '^[6-9][0-9]{9}$'),
  device_id   text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS carnival_players_phone_idx ON public.carnival_players (phone);

REVOKE ALL ON public.carnival_players FROM PUBLIC, authenticated, anonymous;
ALTER TABLE public.carnival_players ENABLE ROW LEVEL SECURITY;
DROP FUNCTION IF EXISTS public.carnival_claim_spin(text, text);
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
  PERFORM 1 FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
   ORDER BY id
   FOR UPDATE;

  SELECT coalesce(sum(weight), 0) INTO v_total
    FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0);
  IF v_total = 0 THEN
    RAISE EXCEPTION 'NO_PRIZES_LEFT' USING ERRCODE = 'P0001';
  END IF;

  v_pick := carnival_secure_random() * v_total;

  SELECT p.* INTO v_prize
    FROM (
      SELECT cp.*,
             sum(cp.weight) OVER (ORDER BY cp.sort_order, cp.id) AS cum
        FROM carnival_prizes cp
       WHERE cp.active AND cp.weight > 0 AND (cp.remaining IS NULL OR cp.remaining > 0)
    ) p
   WHERE p.cum > v_pick
   ORDER BY p.cum
   LIMIT 1;

  UPDATE carnival_prizes
     SET remaining = remaining - 1, updated_at = now()
   WHERE id = v_prize.id AND remaining IS NOT NULL;

  LOOP
    v_try := v_try + 1;
    v_coupon := carnival_random_coupon();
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

CREATE OR REPLACE FUNCTION public.carnival_register(p_full_name text, p_phone text, p_device_id text DEFAULT NULL)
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

  INSERT INTO carnival_players (user_id, email, full_name, phone, device_id)
  VALUES (v_uid, v_email, v_name, v_phone, v_device)
  ON CONFLICT (user_id) DO UPDATE
    SET full_name = EXCLUDED.full_name, phone = EXCLUDED.phone,
        email = coalesce(EXCLUDED.email, carnival_players.email),
        device_id = coalesce(EXCLUDED.device_id, carnival_players.device_id),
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

REVOKE ALL ON FUNCTION public.carnival_claim_spin(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_register(text, text, text)   FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.carnival_claim_spin(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_register(text, text, text)   TO authenticated;
