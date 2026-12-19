-- =====================================================================
--  2026-12-19 (2): customer area (dropdown) saved with each new player.
--  Additive: new nullable column; old rows untouched.
-- =====================================================================
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS location text;

DROP FUNCTION IF EXISTS public.carnival_quick_spin(text, text, text, text);
CREATE OR REPLACE FUNCTION public.carnival_quick_spin(p_full_name text, p_gender text, p_device_id text, p_venue_key text DEFAULT NULL, p_location text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  s         carnival_settings%ROWTYPE;
  v_today   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_name    text := btrim(regexp_replace(coalesce(p_full_name, ''), '\s+', ' ', 'g'));
  v_gender  text := lower(btrim(coalesce(p_gender, '')));
  v_device  text := CASE WHEN p_device_id ~ '^[0-9a-f-]{36}$' THEN p_device_id END;
  v_uid     text;
  v_loc     text := nullif(btrim(regexp_replace(coalesce(p_location, ''), '\s+', ' ', 'g')), '');
  v_total   bigint;
  v_pick    double precision;
  v_pick_id text;
  v_prize   carnival_prizes%ROWTYPE;
  v_coupon  text;
  v_try     int := 0;
  r         carnival_spins%ROWTYPE;
BEGIN
  SELECT * INTO s FROM carnival_settings WHERE id = 1;
  IF s.event_end IS NOT NULL AND v_today > s.event_end THEN
    RAISE EXCEPTION 'EVENT_OVER' USING ERRCODE = 'P0001';
  END IF;
  IF s.venue_key IS NOT NULL AND upper(btrim(coalesce(p_venue_key, ''))) IS DISTINCT FROM upper(s.venue_key) THEN
    RAISE EXCEPTION 'VENUE_KEY_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  IF char_length(v_name) < 2 OR char_length(v_name) > 80 OR v_name !~ '[[:alpha:]]' THEN
    RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE = '22023';
  END IF;
  IF v_gender NOT IN ('male', 'female', 'other') THEN
    RAISE EXCEPTION 'INVALID_GENDER' USING ERRCODE = '22023';
  END IF;
  IF v_loc IS NOT NULL AND char_length(v_loc) > 80 THEN
    RAISE EXCEPTION 'INVALID_LOCATION' USING ERRCODE = '22023';
  END IF;
  IF v_device IS NULL THEN
    RAISE EXCEPTION 'DEVICE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  v_uid := 'device:' || v_device;

  -- Double taps / two tabs on the same phone: only one reaches the draw.
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_device:' || v_device, 0));

  -- One spin per phone (also covers phones that played with the old sign-in flow).
  SELECT * INTO r FROM carnival_spins WHERE device_id = v_device ORDER BY created_at LIMIT 1;
  IF FOUND THEN
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' - 'email_key' - 'email' - 'phone'
           || jsonb_build_object('status', 'already_spun');
  END IF;

  -- Serialise draws so stock and daily caps can't be overshot.
  PERFORM 1 FROM carnival_prize_groups ORDER BY id FOR UPDATE;
  PERFORM 1 FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
   ORDER BY id
   FOR UPDATE;

  -- Bot guard: a single stall can't do more than this; a script making up
  -- device IDs would hit it and could not drain the prize limits.
  IF (SELECT count(*) FROM carnival_spins WHERE created_at > now() - interval '1 minute') >= 15 THEN
    RAISE EXCEPTION 'BUSY_TRY_AGAIN' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO carnival_players (user_id, email, full_name, phone, device_id, gender, location, marketing_consent, created_at, updated_at)
  VALUES (v_uid, NULL, v_name, NULL, v_device, v_gender, v_loc, false, now(), now())
  ON CONFLICT (user_id) DO UPDATE
     SET full_name = EXCLUDED.full_name, gender = EXCLUDED.gender, location = EXCLUDED.location, updated_at = now();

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
         AND NOT EXISTS (SELECT 1 FROM carnival_spins x WHERE x.coupon_code = c.code)
       ORDER BY c.seq LIMIT 1;
      IF v_coupon IS NULL THEN
        RAISE EXCEPTION 'NO_PRIZES_LEFT' USING ERRCODE = 'P0001';
      END IF;
    END IF;
    v_coupon := coalesce(v_coupon, carnival_random_coupon());
    BEGIN
      INSERT INTO carnival_spins (user_id, email, full_name, phone, prize_id, prize_label, coupon_code, device_id, email_key)
      VALUES (v_uid, NULL, v_name, NULL, v_prize.id, v_prize.label, v_coupon, v_device, NULL)
      RETURNING * INTO r;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      IF v_try >= 10 THEN
        RAISE EXCEPTION 'COUPON_GENERATION_FAILED' USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' - 'email_key' - 'email' - 'phone'
         || jsonb_build_object('status', 'won');
END;
$function$;

REVOKE ALL ON FUNCTION public.carnival_quick_spin(text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.carnival_quick_spin(text, text, text, text, text) TO anonymous, authenticated;

-- Dashboard: include each player's locality (patches the live function in place).
DO $do$
DECLARE d text := pg_get_functiondef('public.carnival_dashboard_data()'::regprocedure);
BEGIN
  IF position('''location''' IN d) = 0 THEN
    d := replace(d, '''gender'', pl.gender)', '''gender'', pl.gender, ''location'', pl.location)');
    d := replace(d, '''gender'', pl.gender' || chr(10), '''gender'', pl.gender, ''location'', pl.location' || chr(10));
    EXECUTE d;
  END IF;
END
$do$;
