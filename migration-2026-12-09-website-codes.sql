-- Migration 2026-12-09c: 10% off website code pool
ALTER TABLE public.carnival_spins DROP CONSTRAINT IF EXISTS carnival_spins_coupon_code_check;

ALTER TABLE public.carnival_spins ADD CONSTRAINT carnival_spins_coupon_code_check
  CHECK (coupon_code ~ '^(CARNIVAL|OLIOHH10)-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$');

CREATE TABLE IF NOT EXISTS public.carnival_coupon_pool (
  code        text PRIMARY KEY CHECK (code ~ '^OLIOHH10-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$'),
  group_id    text NOT NULL DEFAULT 'off10',
  seq         integer NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS carnival_coupon_pool_seq_idx ON public.carnival_coupon_pool (group_id, seq);

REVOKE ALL ON public.carnival_coupon_pool FROM PUBLIC, authenticated, anonymous;

ALTER TABLE public.carnival_coupon_pool ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.carnival_mask_coupon(p_code text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE WHEN p_code IS NULL THEN NULL
              ELSE split_part(p_code, '-', 1) || '-•••' || right(p_code, 2) END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_group_open(p_group text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT coalesce((
    SELECT (g.daily_cap IS NULL OR
             (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
               WHERE p.group_id = g.id
                 AND s.created_at >= ((now() AT TIME ZONE 'Asia/Kolkata')::date)::timestamp AT TIME ZONE 'Asia/Kolkata'
                 AND s.created_at <  ((now() AT TIME ZONE 'Asia/Kolkata')::date + 1)::timestamp AT TIME ZONE 'Asia/Kolkata'
             ) < g.daily_cap)
       AND (g.total_cap IS NULL OR
             (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
               WHERE p.group_id = g.id) < g.total_cap)
       AND (NOT EXISTS (SELECT 1 FROM carnival_coupon_pool c WHERE c.group_id = g.id) OR
            EXISTS (SELECT 1 FROM carnival_coupon_pool c WHERE c.group_id = g.id
                     AND NOT EXISTS (SELECT 1 FROM carnival_spins s WHERE s.coupon_code = c.code)))
      FROM carnival_prize_groups g WHERE g.id = p_group), true);
$$;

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

  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_user:' || v_uid, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_phone:' || v_phone, 0));
  IF v_device IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('carnival_device:' || v_device, 0));
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE user_id = v_uid;
  IF FOUND THEN
    RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' || jsonb_build_object('status', 'already_spun');
  END IF;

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

  BEGIN
    EXECUTE 'SELECT email FROM neon_auth."user" WHERE id::text = $1' INTO v_email USING v_uid;
  EXCEPTION WHEN OTHERS THEN
    v_email := NULL;
  END;

  PERFORM 1 FROM carnival_prize_groups ORDER BY id FOR UPDATE;
  PERFORM 1 FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
   ORDER BY id
   FOR UPDATE;

  SELECT coalesce(sum(weight), 0) INTO v_total
    FROM carnival_prizes
   WHERE active AND weight > 0 AND (remaining IS NULL OR remaining > 0)
     AND (group_id IS NULL OR carnival_group_open(group_id));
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
         AND (cp.group_id IS NULL OR carnival_group_open(cp.group_id))
    ) p
   WHERE p.cum > v_pick
   ORDER BY p.cum
   LIMIT 1;

  UPDATE carnival_prizes
     SET remaining = remaining - 1, updated_at = now()
   WHERE id = v_prize.id AND remaining IS NOT NULL;

  LOOP
    v_try := v_try + 1;
    v_coupon := NULL;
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
      IF v_try >= 10 THEN
        RAISE EXCEPTION 'COUPON_GENERATION_FAILED' USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  RETURN to_jsonb(r) - 'user_id' - 'redeemed_by' - 'device_id' || jsonb_build_object('status', 'won');
END;
$$;

CREATE OR REPLACE FUNCTION public.carnival_staff_lookup(p_pin text, p_query text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status text := carnival_check_staff_pin(p_pin);
  v_q      text := upper(btrim(coalesce(p_query, '')));
  v_phone  text;
  r        carnival_spins%ROWTYPE;
BEGIN
  IF v_status <> 'ok' THEN
    RETURN jsonb_build_object('status', v_status);
  END IF;

  v_q := regexp_replace(v_q, '\s+', '', 'g');
  IF v_q ~ '^[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    v_q := 'CARNIVAL-' || v_q;
  ELSIF v_q ~ '^CARNIVAL[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    v_q := 'CARNIVAL-' || substr(v_q, 9);
  END IF;

  IF v_q ~ '^OLIOHH10-?[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    v_q := 'OLIOHH10-' || right(v_q, 5);
  END IF;

  IF v_q ~ '^(CARNIVAL|OLIOHH10)-' THEN
    SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_q;
  ELSE
    v_phone := carnival_normalize_phone(v_q);
    IF v_phone IS NULL THEN
      RETURN jsonb_build_object('status', 'invalid_query');
    END IF;
    SELECT * INTO r FROM carnival_spins WHERE phone = v_phone;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;

  RETURN jsonb_build_object('status', 'found', 'spin', to_jsonb(r) - 'user_id'
           || jsonb_build_object('is_win', coalesce((SELECT is_win FROM carnival_prizes WHERE id = r.prize_id), true)));
END;
$$;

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

CREATE OR REPLACE FUNCTION public.carnival_fill_coupon_pool(p_group text, p_count int)
RETURNS int
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  alphabet constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  v_have int;
  v_code text;
  b bytea;
  i int;
BEGIN
  SELECT count(*) INTO v_have FROM carnival_coupon_pool WHERE group_id = p_group;
  WHILE v_have < p_count LOOP
    b := gen_random_bytes(5); v_code := 'OLIOHH10-';
    FOR i IN 0..4 LOOP v_code := v_code || substr(alphabet, (get_byte(b, i) % 32) + 1, 1); END LOOP;
    IF NOT EXISTS (SELECT 1 FROM carnival_spins WHERE coupon_code = v_code) THEN
      INSERT INTO carnival_coupon_pool (code, group_id, seq) VALUES (v_code, p_group, v_have + 1)
      ON CONFLICT (code) DO NOTHING;
      IF FOUND THEN v_have := v_have + 1; END IF;
    END IF;
  END LOOP;
  RETURN v_have;
END;
$$;

REVOKE ALL ON FUNCTION public.carnival_fill_coupon_pool(text, int) FROM PUBLIC, authenticated, anonymous;

REVOKE ALL ON FUNCTION public.carnival_mask_coupon(text) FROM PUBLIC, authenticated, anonymous;

REVOKE ALL ON FUNCTION public.carnival_group_open(text) FROM PUBLIC, authenticated, anonymous;

SELECT public.carnival_fill_coupon_pool('off10', 100) AS codes;
