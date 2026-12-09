-- Anti-cheat hardening (2026-12-09)
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS event_end date DEFAULT '2026-12-20';
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS venue_key text;
ALTER TABLE public.carnival_spins ADD COLUMN IF NOT EXISTS email_key text;
CREATE UNIQUE INDEX IF NOT EXISTS carnival_spins_email_key_idx ON public.carnival_spins (email_key) WHERE email_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.carnival_normalize_phone(p_phone text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  d text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
BEGIN
  IF length(d) = 12 AND left(d, 2) = '91' THEN
    d := substr(d, 3);
  ELSIF length(d) = 11 AND left(d, 1) = '0' THEN
    d := substr(d, 2);
  END IF;
  IF d ~ '^[6-9][0-9]{9}$'
     AND d !~ '^(.)\1{9}$'                                   -- 9999999999
     AND d !~ '^(..)\1{4}$' AND d !~ '^(.....)\1$'          -- 9898989898, 9876598765
     AND position(d IN '98765432109876543210') = 0           -- 9876543210
     AND position(d IN '01234567890123456789') = 0 THEN      -- 6789012345
    RETURN d;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_check_staff_pin(p_pin text)
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid       text := auth.user_id();
  v_hash      text;
  v_failures  int;
  max_failures constant int := 5;            -- wrong PINs allowed ...
  lock_window  constant interval := '15 minutes'; -- ... per this window
BEGIN
  IF v_uid IS NULL THEN
    RETURN 'not_signed_in';
  END IF;

  SELECT pin_hash INTO v_hash FROM carnival_staff_config WHERE id;
  IF v_hash IS NULL THEN
    RETURN 'not_configured';
  END IF;

  SELECT count(*) INTO v_failures
    FROM carnival_staff_attempts
   WHERE user_id = v_uid
     AND NOT success
     AND attempted_at > now() - lock_window
     AND attempted_at > coalesce(
           (SELECT max(attempted_at) FROM carnival_staff_attempts
             WHERE user_id = v_uid AND success), '-infinity');
  IF v_failures >= max_failures THEN
    RETURN 'locked';
  END IF;
  -- Guessing with many accounts: after 30 wrong PINs in 15 minutes from all
  -- accounts together, only accounts that already got in today may try.
  IF (SELECT count(*) FROM carnival_staff_attempts
       WHERE NOT success AND attempted_at > now() - lock_window) >= 30
     AND NOT EXISTS (SELECT 1 FROM carnival_staff_attempts
                      WHERE user_id = v_uid AND success AND attempted_at > now() - interval '18 hours') THEN
    RETURN 'locked';
  END IF;

  IF p_pin IS NOT NULL AND crypt(p_pin, v_hash) = v_hash THEN
    INSERT INTO carnival_staff_attempts (user_id, success) VALUES (v_uid, true);
    RETURN 'ok';
  END IF;

  INSERT INTO carnival_staff_attempts (user_id, success) VALUES (v_uid, false);
  RETURN 'bad_pin';
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_email_key(p_email text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  e text := lower(btrim(coalesce(p_email, '')));
  l text;
  d text;
BEGIN
  IF e = '' THEN RETURN NULL; END IF;
  IF position('@' IN e) = 0 THEN RETURN e; END IF;
  l := split_part(split_part(e, '@', 1), '+', 1);
  d := split_part(e, '@', 2);
  IF d IN ('gmail.com', 'googlemail.com') THEN
    l := replace(l, '.', '');
    d := 'gmail.com';
  END IF;
  RETURN l || '@' || d;
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_is_disposable_email(p_email text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT split_part(lower(coalesce(p_email, '')), '@', 2) = ANY (ARRAY[
    'mailinator.com','yopmail.com','yopmail.net','yopmail.fr','guerrillamail.com','guerrillamail.info',
    'guerrillamail.net','guerrillamail.org','sharklasers.com','grr.la','10minutemail.com','10minutemail.net',
    'temp-mail.org','temp-mail.io','tempmail.com','tempmail.net','tempmail.dev','tempmailo.com','throwawaymail.com',
    'trashmail.com','trashmail.de','getnada.com','nada.email','dispostable.com','maildrop.cc','mailnesia.com',
    'mintemail.com','fakeinbox.com','emailondeck.com','moakt.com','tempail.com','mohmal.com','mail.tm','mail.gw',
    'tmpmail.org','tmpmail.net','inboxkitten.com','spamgourmet.com','mytemp.email','tempr.email','discard.email',
    'burnermail.io','1secmail.com','1secmail.net','1secmail.org','emailfake.com','crazymailing.com',
    'minuteinbox.com','cs.email','tempinbox.com','mailcatch.com','spam4.me','byom.de','luxusmail.org',
    'dropmail.me','emltmp.com','tmail.ws','txcct.com','vomoto.com','mailpoof.com','fexpost.com','kzccv.com'
  ]);
$$;

CREATE OR REPLACE FUNCTION public.carnival_player_gate(p_uid text, p_venue_key text,
                                                      OUT o_email text, OUT o_email_key text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  s          carnival_settings%ROWTYPE;
  v_verified boolean;
  v_today    date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
BEGIN
  SELECT * INTO s FROM carnival_settings WHERE id = 1;
  IF s.event_end IS NOT NULL AND v_today > s.event_end THEN
    RAISE EXCEPTION 'EVENT_OVER' USING ERRCODE = 'P0001';
  END IF;
  IF s.venue_key IS NOT NULL AND upper(btrim(coalesce(p_venue_key, ''))) IS DISTINCT FROM upper(s.venue_key) THEN
    RAISE EXCEPTION 'VENUE_KEY_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  -- Only inboxes that proved they are real (email code or Google). Blocks
  -- password sign-ups made straight against the auth API with fake emails.
  SELECT u.email, u."emailVerified" INTO o_email, v_verified
    FROM neon_auth."user" u WHERE u.id::text = p_uid;
  IF o_email IS NULL OR NOT coalesce(v_verified, false) THEN
    RAISE EXCEPTION 'EMAIL_NOT_VERIFIED' USING ERRCODE = '28000';
  END IF;
  o_email_key := carnival_email_key(o_email);
  IF carnival_is_disposable_email(o_email_key) THEN
    RAISE EXCEPTION 'DISPOSABLE_EMAIL' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM carnival_spins WHERE email_key = o_email_key AND user_id <> p_uid) THEN
    RAISE EXCEPTION 'EMAIL_ALREADY_PLAYED' USING ERRCODE = 'P0001';
  END IF;
END;
$$;

DROP FUNCTION IF EXISTS public.carnival_claim_spin(text, text, text);
CREATE OR REPLACE FUNCTION public.carnival_claim_spin(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                     p_venue_key text DEFAULT NULL)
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
  v_email_key text;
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
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' - 'email_key' || jsonb_build_object('status', 'already_spun');
  END IF;

  -- Anti-cheat: event dates, stall QR key, real (verified, non-throwaway) inbox,
  -- one spin per inbox (Gmail dots / +tags count as the same inbox).
  SELECT g.o_email, g.o_email_key INTO v_email, v_email_key FROM carnival_player_gate(v_uid, p_venue_key) g;
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_email:' || v_email_key, 0));
  IF EXISTS (SELECT 1 FROM carnival_spins WHERE email_key = v_email_key) THEN
    RAISE EXCEPTION 'EMAIL_ALREADY_PLAYED' USING ERRCODE = 'P0001';
  END IF;
  -- Must have saved name, mobile and gender first (no skipping the details step).
  SELECT gender INTO v_gender FROM carnival_players WHERE user_id = v_uid AND phone = v_phone AND gender IS NOT NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'NOT_REGISTERED' USING ERRCODE = 'P0001';
  END IF;
  IF v_device IS NULL THEN
    RAISE EXCEPTION 'DEVICE_REQUIRED' USING ERRCODE = '22023';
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

  -- Lock in-stock prize rows so two concurrent winners can't both take
  -- the last unit of a limited prize.
  -- Serialise draws so stock and daily caps can't be overshot.
  PERFORM 1 FROM carnival_prize_groups ORDER BY id FOR UPDATE;
  PERFORM 1 FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
   ORDER BY id
   FOR UPDATE;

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
      INSERT INTO carnival_spins (user_id, email, full_name, phone, prize_id, prize_label, coupon_code, device_id, email_key)
      VALUES (v_uid, v_email, v_name, v_phone, v_prize.id, v_prize.label, v_coupon, v_device, v_email_key)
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

  RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' - 'email_key' || jsonb_build_object('status', 'won');
END;
$$;

DROP FUNCTION IF EXISTS public.carnival_register(text, text, text, boolean, text);
CREATE OR REPLACE FUNCTION public.carnival_register(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                   p_marketing_consent boolean DEFAULT NULL,
                                                   p_gender text DEFAULT NULL,
                                                   p_venue_key text DEFAULT NULL)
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

  -- Returning player: show their result, whatever else has changed.
  SELECT * INTO r FROM carnival_spins WHERE user_id = v_uid;
  IF FOUND THEN
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' - 'email_key' || jsonb_build_object('status', 'already_spun');
  END IF;
  IF v_gender IS NULL THEN
    RAISE EXCEPTION 'INVALID_GENDER' USING ERRCODE = '22023';
  END IF;
  SELECT g.o_email INTO v_email FROM carnival_player_gate(v_uid, p_venue_key) g;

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

REVOKE ALL ON FUNCTION public.carnival_claim_spin(text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_register(text, text, text, boolean, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_email_key(text)            FROM PUBLIC, authenticated, anonymous;
REVOKE ALL ON FUNCTION public.carnival_player_gate(text, text)    FROM PUBLIC, authenticated, anonymous;
REVOKE ALL ON FUNCTION public.carnival_is_disposable_email(text)  FROM PUBLIC, authenticated, anonymous;
GRANT EXECUTE ON FUNCTION public.carnival_claim_spin(text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_register(text, text, text, boolean, text, text) TO authenticated;

