-- =====================================================================
--  Counter portal (counter.html): redeem coupons + billing + day-end report
--  2026-12-20
--
--  Staff log in with the same username/password as dashboard.html
--  (carnival_admin_login). Every function below checks that session token.
--
--  Tables
--    carnival_pos_items       the buttons on the billing screen (price + what
--                             each one takes out of stock). Edit prices here.
--    carnival_pos_sales       one row per saved bill (cash / upi / free)
--    carnival_pos_sale_lines  the items on each bill
--    carnival_pos_stock       opening stock per day, typed in on the report tab
--
--  "Day" = India date (Asia/Kolkata).
--  After applying: refresh the Data API schema cache.
-- =====================================================================

CREATE TABLE IF NOT EXISTS public.carnival_pos_items (
  id          text PRIMARY KEY,
  section     text NOT NULL,          -- bowls | packs | combos | offers | free
  label       text NOT NULL,
  price       integer NOT NULL CHECK (price >= 0),   -- rupees
  red_packs   integer NOT NULL DEFAULT 0,
  pink_packs  integer NOT NULL DEFAULT 0,
  red_bowls   integer NOT NULL DEFAULT 0,
  pink_bowls  integer NOT NULL DEFAULT 0,
  caps        integer NOT NULL DEFAULT 0,
  sort        integer NOT NULL DEFAULT 0,
  active      boolean NOT NULL DEFAULT true,
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.carnival_pos_sales (
  id           bigserial PRIMARY KEY,
  sale_day     date NOT NULL DEFAULT (now() AT TIME ZONE 'Asia/Kolkata')::date,
  created_at   timestamptz NOT NULL DEFAULT now(),
  pay_mode     text NOT NULL CHECK (pay_mode IN ('cash', 'upi', 'free')),
  total        integer NOT NULL CHECK (total >= 0),
  coupon_code  text,
  staff        text,
  voided       boolean NOT NULL DEFAULT false,
  voided_at    timestamptz,
  voided_by    text
);
CREATE INDEX IF NOT EXISTS carnival_pos_sales_day_idx ON public.carnival_pos_sales (sale_day, created_at DESC);

CREATE TABLE IF NOT EXISTS public.carnival_pos_sale_lines (
  sale_id     bigint NOT NULL REFERENCES public.carnival_pos_sales(id) ON DELETE CASCADE,
  item_id     text NOT NULL,
  label       text NOT NULL,
  qty         integer NOT NULL CHECK (qty > 0),
  unit_price  integer NOT NULL,
  red_packs   integer NOT NULL DEFAULT 0,   -- totals for this line (qty × item)
  pink_packs  integer NOT NULL DEFAULT 0,
  red_bowls   integer NOT NULL DEFAULT 0,
  pink_bowls  integer NOT NULL DEFAULT 0,
  caps        integer NOT NULL DEFAULT 0,
  PRIMARY KEY (sale_id, item_id)
);

CREATE TABLE IF NOT EXISTS public.carnival_pos_stock (
  day         date NOT NULL,
  unit        text NOT NULL CHECK (unit IN ('red_packs', 'pink_packs', 'red_bowls', 'pink_bowls', 'caps')),
  opening     integer NOT NULL CHECK (opening >= 0),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (day, unit)
);

REVOKE ALL ON public.carnival_pos_items, public.carnival_pos_sales, public.carnival_pos_sale_lines, public.carnival_pos_stock
  FROM PUBLIC, authenticated, anonymous;
REVOKE ALL ON SEQUENCE public.carnival_pos_sales_id_seq FROM PUBLIC, authenticated, anonymous;
ALTER TABLE public.carnival_pos_items      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_pos_sales      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_pos_sale_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_pos_stock      ENABLE ROW LEVEL SECURITY;

-- Menu (The Soirée menu). Offer prices = the packs the customer pays for at MRP.
INSERT INTO public.carnival_pos_items (id, section, label, price, red_packs, pink_packs, red_bowls, pink_bowls, caps, sort) VALUES
  ('bowl_red',   'bowls',  'Red bowl',              100, 0, 0, 1, 0, 0, 10),
  ('bowl_pink',  'bowls',  'Pink bowl',             100, 0, 0, 0, 1, 0, 11),
  ('pack_red',   'packs',  'Red pack',               89, 1, 0, 0, 0, 0, 20),
  ('pack_pink',  'packs',  'Pink pack',              99, 0, 1, 0, 0, 0, 21),
  ('duo',        'combos', 'The Duo (1 Red + 1 Pink)', 188, 1, 1, 0, 0, 0, 30),
  ('party6',     'combos', 'Party of Six (3 Red + 3 Pink)', 499, 3, 3, 0, 0, 0, 31),
  ('bogo_red',   'offers', 'Buy 1 Get 1 · Red',      89, 2, 0, 0, 0, 0, 40),
  ('bogo_pink',  'offers', 'Buy 1 Get 1 · Pink',     99, 0, 2, 0, 0, 0, 41),
  ('b3g3_red',   'offers', 'Buy 3 Get 3 · Red',     267, 6, 0, 0, 0, 0, 42),
  ('b3g3_pink',  'offers', 'Buy 3 Get 3 · Pink',    297, 0, 6, 0, 0, 0, 43),
  ('b5g5_red',   'offers', 'Buy 5 Get 5 · Red',     445, 10, 0, 0, 0, 0, 44),
  ('b5g5_pink',  'offers', 'Buy 5 Get 5 · Pink',    495, 0, 10, 0, 0, 0, 45),
  ('free_red',   'free',   'Free pack · Red',         0, 1, 0, 0, 0, 0, 50),
  ('free_pink',  'free',   'Free pack · Pink',        0, 0, 1, 0, 0, 0, 51),
  ('off10_red',  'offers', '10% off · Red pack',     80, 1, 0, 0, 0, 0, 46),
  ('off10_pink', 'offers', '10% off · Pink pack',    89, 0, 1, 0, 0, 0, 47),
  ('cap',        'free',   'Oli Ohh cap',             0, 0, 0, 0, 0, 1, 52)
ON CONFLICT (id) DO NOTHING;

-- ---------------------------------------------------------------------
-- Session check: returns the username for a live dashboard token, else NULL.
-- Renews the 7-day sliding session like carnival_admin_dashboard.
CREATE OR REPLACE FUNCTION public.carnival_admin_session_user(p_token text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user text;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN
    RETURN NULL;
  END IF;
  UPDATE carnival_admin_sessions SET expires_at = now() + interval '7 days'
   WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now()
  RETURNING username INTO v_user;
  RETURN v_user;
END;
$function$;
REVOKE ALL ON FUNCTION public.carnival_admin_session_user(text) FROM PUBLIC, authenticated, anonymous;

-- Coupon text typed by staff -> canonical code (CARNIVAL-XXXXX / OLIOHH10-XXXXX), or NULL.
CREATE OR REPLACE FUNCTION public.carnival_pos_normalize_code(p_query text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v text := regexp_replace(upper(coalesce(p_query, '')), '[^A-Z0-9]', '', 'g');
BEGIN
  IF v ~ '^[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    RETURN 'CARNIVAL-' || v;
  ELSIF v ~ '^CARNIVAL[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    RETURN 'CARNIVAL-' || right(v, 5);
  ELSIF v ~ '^OLIOHH10[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$' THEN
    RETURN 'OLIOHH10-' || right(v, 5);
  END IF;
  RETURN NULL;
END;
$function$;

-- ---------------------------------------------------------------------
-- Menu for the billing buttons.
CREATE OR REPLACE FUNCTION public.carnival_pos_items_list(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user text := carnival_admin_session_user(p_token);
BEGIN
  IF v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  RETURN jsonb_build_object('status', 'ok', 'user', v_user, 'items', coalesce((
    SELECT jsonb_agg(to_jsonb(i) - 'updated_at' - 'active' ORDER BY i.sort, i.id)
      FROM carnival_pos_items i WHERE i.active), '[]'::jsonb));
END;
$function$;

-- ---------------------------------------------------------------------
-- Look up a coupon (does not change anything).
CREATE OR REPLACE FUNCTION public.carnival_pos_lookup(p_token text, p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_code text := carnival_pos_normalize_code(p_code);
  r      carnival_spins%ROWTYPE;
BEGIN
  IF carnival_admin_session_user(p_token) IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_code IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_code');
  END IF;
  SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_code;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found', 'coupon_code', v_code);
  END IF;
  RETURN jsonb_build_object('status', 'found', 'spin', jsonb_build_object(
    'coupon_code', r.coupon_code, 'prize_id', r.prize_id, 'prize_label', r.prize_label,
    'full_name', r.full_name, 'created_at', r.created_at,
    'redeemed', r.redeemed, 'redeemed_at', r.redeemed_at, 'redeemed_by', r.redeemed_by,
    'is_win', coalesce((SELECT is_win FROM carnival_prizes WHERE id = r.prize_id), true)));
END;
$function$;

-- Mark a coupon as redeemed (once only).
CREATE OR REPLACE FUNCTION public.carnival_pos_redeem(p_token text, p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user text := carnival_admin_session_user(p_token);
  v_code text := carnival_pos_normalize_code(p_code);
  r      carnival_spins%ROWTYPE;
BEGIN
  IF v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_code IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_code');
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_code;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found', 'coupon_code', v_code);
  END IF;
  IF NOT coalesce((SELECT is_win FROM carnival_prizes WHERE id = r.prize_id), true) THEN
    RETURN jsonb_build_object('status', 'no_prize');
  END IF;

  UPDATE carnival_spins
     SET redeemed = true, redeemed_at = now(), redeemed_by = 'counter:' || v_user
   WHERE coupon_code = v_code AND NOT redeemed
  RETURNING * INTO r;
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'redeemed', 'spin', jsonb_build_object(
      'coupon_code', r.coupon_code, 'prize_id', r.prize_id, 'prize_label', r.prize_label,
      'full_name', r.full_name, 'redeemed_at', r.redeemed_at, 'redeemed_by', r.redeemed_by));
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_code;
  RETURN jsonb_build_object('status', 'already_redeemed', 'spin', jsonb_build_object(
    'coupon_code', r.coupon_code, 'prize_id', r.prize_id, 'prize_label', r.prize_label,
    'full_name', r.full_name, 'redeemed_at', r.redeemed_at, 'redeemed_by', r.redeemed_by));
END;
$function$;

-- ---------------------------------------------------------------------
-- Save a bill. p_items = [{"id":"pack_red","qty":2}, ...]. Prices come from
-- carnival_pos_items on the server, never from the page.
CREATE OR REPLACE FUNCTION public.carnival_pos_save_sale(p_token text, p_items jsonb, p_pay_mode text, p_coupon_code text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user  text := carnival_admin_session_user(p_token);
  v_mode  text := lower(btrim(coalesce(p_pay_mode, '')));
  v_total integer;
  v_count integer;
  v_bad   integer;
  v_id    bigint;
BEGIN
  IF v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 OR jsonb_array_length(p_items) > 50 THEN
    RETURN jsonb_build_object('status', 'empty');
  END IF;

  -- Each item id must appear once; qty 1..999.
  WITH cart AS (
    SELECT e->>'id' AS item_id, sum((e->>'qty')::integer) AS qty
      FROM jsonb_array_elements(p_items) e
     WHERE (e->>'qty') ~ '^[0-9]{1,3}$' AND (e->>'qty')::integer > 0
     GROUP BY e->>'id')
  SELECT count(*) FILTER (WHERE i.id IS NULL), count(*), sum(c.qty * i.price)
    INTO v_bad, v_count, v_total
    FROM cart c LEFT JOIN carnival_pos_items i ON i.id = c.item_id AND i.active;
  IF v_count = 0 OR v_bad > 0 OR v_count <> jsonb_array_length(p_items) THEN
    RETURN jsonb_build_object('status', 'bad_item');
  END IF;

  IF v_total = 0 THEN
    v_mode := 'free';
  ELSIF v_mode NOT IN ('cash', 'upi') THEN
    RETURN jsonb_build_object('status', 'pick_payment');
  END IF;

  INSERT INTO carnival_pos_sales (pay_mode, total, coupon_code, staff)
  VALUES (v_mode, v_total, carnival_pos_normalize_code(p_coupon_code), v_user)
  RETURNING id INTO v_id;

  INSERT INTO carnival_pos_sale_lines (sale_id, item_id, label, qty, unit_price, red_packs, pink_packs, red_bowls, pink_bowls, caps)
  SELECT v_id, i.id, i.label, c.qty, i.price, c.qty * i.red_packs, c.qty * i.pink_packs,
         c.qty * i.red_bowls, c.qty * i.pink_bowls, c.qty * i.caps
    FROM (SELECT e->>'id' AS item_id, (e->>'qty')::integer AS qty FROM jsonb_array_elements(p_items) e) c
    JOIN carnival_pos_items i ON i.id = c.item_id;

  RETURN jsonb_build_object('status', 'saved', 'sale_id', v_id, 'total', v_total, 'pay_mode', v_mode);
END;
$function$;

-- Cancel a wrong bill (kept in the table, left out of totals).
CREATE OR REPLACE FUNCTION public.carnival_pos_void_sale(p_token text, p_sale_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user text := carnival_admin_session_user(p_token);
BEGIN
  IF v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  UPDATE carnival_pos_sales SET voided = true, voided_at = now(), voided_by = v_user
   WHERE id = p_sale_id AND NOT voided;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;
  RETURN jsonb_build_object('status', 'voided', 'sale_id', p_sale_id);
END;
$function$;

-- Opening stock for a day. p_stock = {"red_packs":200,"pink_packs":200,...}
CREATE OR REPLACE FUNCTION public.carnival_pos_set_stock(p_token text, p_day date, p_stock jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user text := carnival_admin_session_user(p_token);
  v_day  date := coalesce(p_day, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  k      text;
BEGIN
  IF v_user IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF p_stock IS NULL OR jsonb_typeof(p_stock) <> 'object' THEN
    RETURN jsonb_build_object('status', 'bad_input');
  END IF;
  FOREACH k IN ARRAY ARRAY['red_packs', 'pink_packs', 'red_bowls', 'pink_bowls', 'caps'] LOOP
    IF p_stock ? k THEN
      IF p_stock->>k IS NULL OR p_stock->>k = '' THEN
        DELETE FROM carnival_pos_stock WHERE day = v_day AND unit = k;
      ELSIF (p_stock->>k) ~ '^[0-9]{1,6}$' THEN
        INSERT INTO carnival_pos_stock (day, unit, opening) VALUES (v_day, k, (p_stock->>k)::integer)
        ON CONFLICT (day, unit) DO UPDATE SET opening = EXCLUDED.opening, updated_at = now();
      ELSE
        RETURN jsonb_build_object('status', 'bad_input', 'unit', k);
      END IF;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('status', 'saved');
END;
$function$;

-- Day-end report: money by payment mode, items sold, stock used/left,
-- coupons redeemed, and the day's bills.
CREATE OR REPLACE FUNCTION public.carnival_pos_report(p_token text, p_day date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_day date := coalesce(p_day, (now() AT TIME ZONE 'Asia/Kolkata')::date);
BEGIN
  IF carnival_admin_session_user(p_token) IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  RETURN jsonb_build_object(
    'status', 'ok',
    'day', v_day,
    'money', (
      SELECT jsonb_build_object(
        'cash',  coalesce(sum(total) FILTER (WHERE pay_mode = 'cash'), 0),
        'upi',   coalesce(sum(total) FILTER (WHERE pay_mode = 'upi'), 0),
        'total', coalesce(sum(total), 0),
        'bills', count(*),
        'cash_bills', count(*) FILTER (WHERE pay_mode = 'cash'),
        'upi_bills',  count(*) FILTER (WHERE pay_mode = 'upi'),
        'free_bills', count(*) FILTER (WHERE pay_mode = 'free'))
        FROM carnival_pos_sales WHERE sale_day = v_day AND NOT voided),
    'items', coalesce((
      SELECT jsonb_agg(x ORDER BY x.sort, x.item_id) FROM (
        SELECT l.item_id, max(l.label) AS label, sum(l.qty) AS qty, sum(l.qty * l.unit_price) AS amount,
               coalesce(max(i.sort), 999) AS sort
          FROM carnival_pos_sale_lines l
          JOIN carnival_pos_sales s ON s.id = l.sale_id AND s.sale_day = v_day AND NOT s.voided
          LEFT JOIN carnival_pos_items i ON i.id = l.item_id
         GROUP BY l.item_id) x), '[]'::jsonb),
    'used', (
      SELECT jsonb_build_object(
        'red_packs',  coalesce(sum(l.red_packs), 0),
        'pink_packs', coalesce(sum(l.pink_packs), 0),
        'red_bowls',  coalesce(sum(l.red_bowls), 0),
        'pink_bowls', coalesce(sum(l.pink_bowls), 0),
        'caps',       coalesce(sum(l.caps), 0))
        FROM carnival_pos_sale_lines l
        JOIN carnival_pos_sales s ON s.id = l.sale_id AND s.sale_day = v_day AND NOT s.voided),
    'opening', coalesce((SELECT jsonb_object_agg(unit, opening) FROM carnival_pos_stock WHERE day = v_day), '{}'::jsonb),
    'coupons', coalesce((
      SELECT jsonb_agg(jsonb_build_object('prize_id', prize_id, 'label', label, 'count', n) ORDER BY n DESC)
        FROM (SELECT prize_id, max(prize_label) AS label, count(*) AS n
                FROM carnival_spins
               WHERE redeemed AND (redeemed_at AT TIME ZONE 'Asia/Kolkata')::date = v_day
               GROUP BY prize_id) c), '[]'::jsonb),
    'sales', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'id', s.id, 'created_at', s.created_at, 'pay_mode', s.pay_mode, 'total', s.total,
               'coupon_code', s.coupon_code, 'staff', s.staff, 'voided', s.voided,
               'lines', (SELECT jsonb_agg(jsonb_build_object('label', l.label, 'qty', l.qty) ORDER BY l.item_id)
                           FROM carnival_pos_sale_lines l WHERE l.sale_id = s.id))
             ORDER BY s.created_at DESC)
        FROM carnival_pos_sales s WHERE s.sale_day = v_day), '[]'::jsonb));
END;
$function$;

REVOKE ALL ON FUNCTION public.carnival_pos_items_list(text)                     FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_lookup(text, text)                   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_redeem(text, text)                   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_save_sale(text, jsonb, text, text)   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_void_sale(text, bigint)              FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_set_stock(text, date, jsonb)         FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_report(text, date)                   FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.carnival_pos_items_list(text)                   TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_lookup(text, text)                 TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_redeem(text, text)                 TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_save_sale(text, jsonb, text, text) TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_void_sale(text, bigint)            TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_set_stock(text, date, jsonb)       TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_report(text, date)                 TO anonymous, authenticated;
