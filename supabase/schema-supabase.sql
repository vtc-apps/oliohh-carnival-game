-- =====================================================================
--  Oliohh Carnival · Spin-the-Wheel · SUPABASE setup script
-- ---------------------------------------------------------------------
--  Supabase version of ../schema.sql (same tables, functions, limits and
--  anti-cheat rules). Differences from the Neon version:
--  * user id = auth.uid()::text, sign-in emails come from auth.users
--    (email_confirmed_at set = verified), API roles are anon/authenticated
--  * pgcrypto lives in the `extensions` schema
--  * Supabase grants new functions to anon/authenticated by default, so
--    every carnival_* function is revoked first and re-granted explicitly.
--
--  Security model (why there are functions, not just table policies):
--  * GitHub Pages is a public static host, so anything in index.html or
--    redeem.html can be read and modified by visitors.
--  * Therefore the browser is NEVER trusted to pick a prize, generate a
--    coupon, or mark a coupon redeemed. Those happen inside the
--    SECURITY DEFINER functions below, which run in Postgres and are
--    called through the Data API (`client.rpc(...)`).
--  * Customers can only SELECT their own row (RLS). They have no direct
--    INSERT/UPDATE/DELETE privilege on carnival_spins.
--  * Staff PIN is stored as a bcrypt hash in the database and checked
--    server-side, with per-account lockout after repeated wrong PINs.
--
--  The script is idempotent: you can run it again to apply changes.
--  Re-running does NOT reset spins or prize stock that already exist
--  (prize rows are upserted: labels/colors/weights update, remaining
--  stock is only set on first insert).
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- ---------------------------------------------------------------------
-- 1. PRIZES (server-side source of truth for weights and stock)
--    The `id` values MUST match the `id` values in the PRIZES array at
--    the top of index.html (that array controls only wheel labels and
--    colors; it has no say in who wins what).
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_prizes (
  id          text PRIMARY KEY CHECK (id ~ '^[a-z0-9_]{2,40}$'),
  label       text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 60),
  weight      integer NOT NULL CHECK (weight >= 0),          -- relative probability
  remaining   integer CHECK (remaining IS NULL OR remaining >= 0), -- NULL = unlimited
  active      boolean NOT NULL DEFAULT true,
  sort_order  integer NOT NULL DEFAULT 0,
  updated_at  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.carnival_prizes ADD COLUMN IF NOT EXISTS is_win boolean NOT NULL DEFAULT true;

-- Seed / update the prize table (matches the Oli Ohh wheel artwork).
--   weight    : relative chance. Probability = weight / sum(weights of prizes still in stock).
--               These weights add up to 100, so each one reads as a percentage.
--   remaining : how many of this prize can still be given out (NULL = unlimited).
--   is_win    : false = "Better luck next time" (no coupon to redeem).
--   Keep at least one unlimited (remaining = NULL) prize so the wheel
--   never runs dry.
INSERT INTO public.carnival_prizes (id, label, weight, remaining, is_win, active, sort_order) VALUES
  ('free_packet',    'Free Oli Ohh pasta packet',                    6, NULL, true,  true, 1),
  ('pushups_packet', '50 push-ups = free Oli Ohh pasta packet',      18, NULL, true,  true, 2),
  ('reel_packet',    'Reel + story = free Oli Ohh pasta packet',    18, NULL, true,  true, 3),
  ('pic_packet',     'Post a pic = free Oli Ohh pasta packet',      18, NULL, true,  true, 4),
  ('bogo',           'Buy 1 get 1 free',                             8, NULL, true,  true, 5),
  ('off10_online',   '10% off on oliohh.in',                        14, NULL, true,  true, 6),
  ('off10_code',     '10% off coupon code',                         14, NULL, true,  true, 7),
  ('better_luck',    'Better luck next time',                       48, NULL, false, true, 8)
ON CONFLICT (id) DO UPDATE
  SET label      = EXCLUDED.label,
      weight     = EXCLUDED.weight,
      is_win     = EXCLUDED.is_win,
      active     = EXCLUDED.active,
      sort_order = EXCLUDED.sort_order,
      updated_at = now();
-- Retire prizes from the first draft of the wheel (kept for history).
UPDATE public.carnival_prizes SET active = false, updated_at = now()
 WHERE id IN ('grand_prize','voucher_500','free_ride','voucher_100','snack_combo','keychain','discount_10','mystery_gift');
-- To top up stock later, run e.g.:
--   UPDATE public.carnival_prizes SET remaining = remaining + 20 WHERE id = 'free_packet';

-- ---------------------------------------------------------------------
-- 1b. DAILY LIMITS per prize type (2-day event). Prizes in a group share
--     one cap. "Day" = calendar day in India time (Asia/Kolkata). When a
--     group hits today's cap (or its event total), its prizes drop out of
--     the draw until the next day; "Better luck" fills the gap.
--     Change caps any time, e.g.:
--       UPDATE carnival_prize_groups SET daily_cap = 35, total_cap = 70 WHERE id = 'free_pasta';
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_prize_groups (
  id          text PRIMARY KEY CHECK (id ~ '^[a-z0-9_]{2,40}$'),
  label       text NOT NULL,
  daily_cap   integer CHECK (daily_cap IS NULL OR daily_cap >= 0),  -- NULL = no daily limit
  total_cap   integer CHECK (total_cap IS NULL OR total_cap >= 0),  -- NULL = no event limit
  sort_order  integer NOT NULL DEFAULT 0
);
-- Event hours (India time) used to spread each day's prizes evenly:
-- by any moment, a group can only have given out its share of the
-- daily limit for the time passed, plus pace_buffer. Example: 30 free
-- pasta a day over 11 hours = about 3 an hour.
CREATE TABLE IF NOT EXISTS public.carnival_settings (
  id          int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  day_start   time NOT NULL DEFAULT '11:00',
  day_end     time NOT NULL DEFAULT '22:00' CHECK (day_end > day_start),
  pace_buffer int  NOT NULL DEFAULT 2 CHECK (pace_buffer >= 0),
  event_start date DEFAULT '2026-12-19'  -- "Clear all test data" works only before this day
);
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS event_start date DEFAULT '2026-12-19';
-- Anti-cheat settings:
--   event_end : last day (India date) anyone can register or spin.
--   venue_key : if set, players must open the game from the stall QR code
--               (game link ending ?k=<venue_key>). NULL = off.
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS event_end date DEFAULT '2026-12-20';
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS venue_key text;
INSERT INTO public.carnival_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

INSERT INTO public.carnival_prize_groups (id, label, daily_cap, total_cap, sort_order) VALUES
  ('free_pasta', 'Free pasta packet',                 30,  60, 1),
  ('challenge',  'Challenges (push-ups, reel, pic)',  60, 120, 2),
  ('bogo',       'Buy 1 Get 1',                       40,  80, 3),
  ('off10',      '10% off',                           50, 100, 4)
ON CONFLICT (id) DO UPDATE
  SET label = EXCLUDED.label, daily_cap = EXCLUDED.daily_cap,
      total_cap = EXCLUDED.total_cap, sort_order = EXCLUDED.sort_order;

ALTER TABLE public.carnival_prizes ADD COLUMN IF NOT EXISTS group_id text REFERENCES public.carnival_prize_groups(id);
UPDATE public.carnival_prizes SET group_id = CASE
         WHEN id = 'free_packet' THEN 'free_pasta'
         WHEN id IN ('pushups_packet', 'reel_packet', 'pic_packet') THEN 'challenge'
         WHEN id = 'bogo' THEN 'bogo'
         WHEN id IN ('off10_online', 'off10_code') THEN 'off10'
       END, updated_at = now()
 WHERE active;

-- ---------------------------------------------------------------------
-- 2. SPINS (one row per winner; uniqueness enforces 1 spin per user
--    AND 1 spin per phone number)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_spins (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id      text NOT NULL DEFAULT ((auth.uid())::text),
  email        text,
  full_name    text NOT NULL CHECK (char_length(full_name) BETWEEN 2 AND 80),
  phone        text NOT NULL CHECK (phone ~ '^[6-9][0-9]{9}$'),
  prize_id     text NOT NULL REFERENCES public.carnival_prizes (id),
  prize_label  text NOT NULL,
  coupon_code  text NOT NULL CHECK (coupon_code ~ '^(CARNIVAL|OLIOHH10)-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$'),
  redeemed     boolean NOT NULL DEFAULT false,
  redeemed_at  timestamptz,
  redeemed_by  text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT carnival_spins_user_id_key     UNIQUE (user_id),
  CONSTRAINT carnival_spins_phone_key       UNIQUE (phone),
  CONSTRAINT carnival_spins_coupon_code_key UNIQUE (coupon_code),
  CONSTRAINT carnival_spins_redeemed_consistency
    CHECK ((redeemed AND redeemed_at IS NOT NULL) OR (NOT redeemed AND redeemed_at IS NULL))
);

CREATE INDEX IF NOT EXISTS carnival_spins_created_at_idx ON public.carnival_spins (created_at DESC);

-- Device marker: a random ID the browser keeps (localStorage + cookie).
-- Used to stop a second account from spinning on the same phone.
ALTER TABLE public.carnival_spins ADD COLUMN IF NOT EXISTS device_id text;
CREATE INDEX IF NOT EXISTS carnival_spins_prize_time_idx ON public.carnival_spins (prize_id, created_at);
CREATE INDEX IF NOT EXISTS carnival_spins_device_idx ON public.carnival_spins (device_id) WHERE device_id IS NOT NULL;
-- One spin per real inbox: Gmail dots/"+tags" and other "+tags" collapse to one key.
ALTER TABLE public.carnival_spins ADD COLUMN IF NOT EXISTS email_key text;
CREATE UNIQUE INDEX IF NOT EXISTS carnival_spins_email_key_idx ON public.carnival_spins (email_key) WHERE email_key IS NOT NULL;

-- ---------------------------------------------------------------------
-- 2b. PLAYERS: name + mobile captured at sign-up (before any spin), so
--     you have every registration even if the person never spins.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_players (
  user_id     text PRIMARY KEY,
  email       text,
  full_name   text NOT NULL CHECK (char_length(full_name) BETWEEN 2 AND 80),
  phone       text NOT NULL CHECK (phone ~ '^[6-9][0-9]{9}$'),
  device_id   text,
  marketing_consent boolean NOT NULL DEFAULT false,  -- ticked "send me future coupons and offers"
  gender      text CHECK (gender IN ('male', 'female', 'other')),
  consent_at  timestamptz,                           -- when it was ticked (NULL if not)
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS marketing_consent boolean NOT NULL DEFAULT false;
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS consent_at timestamptz;
ALTER TABLE public.carnival_players ADD COLUMN IF NOT EXISTS gender text CHECK (gender IN ('male', 'female', 'other'));
CREATE INDEX IF NOT EXISTS carnival_players_phone_idx ON public.carnival_players (phone);

-- Allow website discount codes (OLIOHH10-XXXXX) as well as CARNIVAL-XXXXX.
ALTER TABLE public.carnival_spins DROP CONSTRAINT IF EXISTS carnival_spins_coupon_code_check;
ALTER TABLE public.carnival_spins ADD CONSTRAINT carnival_spins_coupon_code_check
  CHECK (coupon_code ~ '^(CARNIVAL|OLIOHH10)-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$');

-- ---------------------------------------------------------------------
-- 2c. 10% OFF CODE POOL: a fixed list of codes to add to the oliohh.in
--     store as one 10% discount. A 10% off winner gets the first free
--     code; a code is "in use" while a spin row holds it, so deleting
--     that customer from the dashboard frees it for the next winner.
--     If the pool runs out, 10% off prizes stop being drawn.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_coupon_pool (
  code        text PRIMARY KEY CHECK (code ~ '^OLIOHH10-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{5}$'),
  group_id    text NOT NULL DEFAULT 'off10',
  seq         integer NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS carnival_coupon_pool_seq_idx ON public.carnival_coupon_pool (group_id, seq);

-- ---------------------------------------------------------------------
-- 3. STAFF PIN + brute-force protection
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carnival_staff_config (
  id          boolean PRIMARY KEY DEFAULT true CHECK (id),  -- single-row table
  pin_hash    text NOT NULL,
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.carnival_staff_attempts (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id       text NOT NULL,
  success       boolean NOT NULL,
  attempted_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS carnival_staff_attempts_user_idx
  ON public.carnival_staff_attempts (user_id, attempted_at DESC);

-- ---------------------------------------------------------------------
-- 4. PRIVILEGES
--    The Data API's "Grant public schema access" option gives the
--    `authenticated` role full CRUD on every public table (including
--    future ones). Undo that for these tables and grant only what the
--    browser genuinely needs.
-- ---------------------------------------------------------------------
REVOKE ALL ON public.carnival_prizes         FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_prize_groups   FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_settings       FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_coupon_pool    FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_spins          FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_staff_config   FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_staff_attempts FROM PUBLIC, authenticated, anon;
REVOKE ALL ON public.carnival_players        FROM PUBLIC, authenticated, anon;

GRANT USAGE ON SCHEMA public TO authenticated;
-- Customers may read (only) their own spin row; RLS below narrows it.
GRANT SELECT ON public.carnival_spins TO authenticated;

-- ---------------------------------------------------------------------
-- 5. ROW-LEVEL SECURITY
-- ---------------------------------------------------------------------
ALTER TABLE public.carnival_prize_groups   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_settings       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_coupon_pool    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_prizes         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_spins          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_staff_config   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_staff_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_players        ENABLE ROW LEVEL SECURITY;
-- carnival_prizes / staff tables: RLS on with no policies = no direct
-- API access at all. Only the SECURITY DEFINER functions touch them.

DROP POLICY IF EXISTS carnival_spins_select_own ON public.carnival_spins;
CREATE POLICY carnival_spins_select_own ON public.carnival_spins
  FOR SELECT TO authenticated
  USING ((SELECT (auth.uid())::text) = user_id);

-- Defense in depth: even if someone later re-grants INSERT to
-- `authenticated`, a user could only ever insert a row for themselves.
-- (INSERT is intentionally NOT granted: spins are created exclusively
-- by carnival_claim_spin(), which picks the prize server-side.)
DROP POLICY IF EXISTS carnival_spins_insert_own ON public.carnival_spins;
CREATE POLICY carnival_spins_insert_own ON public.carnival_spins
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT (auth.uid())::text) = user_id);

-- Staff lookup/update: there is deliberately no RLS policy granting
-- staff broad SELECT/UPDATE, because every staff member's browser
-- request arrives as the same `authenticated` role as customers, and a
-- PIN typed into a web page cannot be seen by an RLS policy. Staff
-- access is instead gated by carnival_staff_lookup() and
-- carnival_staff_redeem() below, which verify the hashed PIN first.

-- ---------------------------------------------------------------------
-- 6. HELPER FUNCTIONS (internal, not callable from the API)
-- ---------------------------------------------------------------------

-- Normalise Indian mobile numbers: "+91 98765-43210", "098765 43210",
-- "919876543210" -> "9876543210". Returns NULL if invalid.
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

-- Unbiased random coupon: CARNIVAL- + 5 chars from a 32-char alphabet
-- without look-alikes (no 0/O, 1/I). 256 is divisible by 32 => no bias.
CREATE OR REPLACE FUNCTION public.carnival_random_coupon()
RETURNS text
LANGUAGE plpgsql
VOLATILE
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  alphabet constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  b bytea := gen_random_bytes(5);
  s text := '';
  i int;
BEGIN
  FOR i IN 0..4 LOOP
    s := s || substr(alphabet, (get_byte(b, i) % 32) + 1, 1);
  END LOOP;
  RETURN 'CARNIVAL-' || s;
END;
$$;

-- Cryptographically random float in [0, 1).
CREATE OR REPLACE FUNCTION public.carnival_secure_random()
RETURNS double precision
LANGUAGE sql
VOLATILE
SET search_path = public, extensions, pg_temp
AS $$
  SELECT ('x' || encode(gen_random_bytes(6), 'hex'))::bit(48)::bigint::double precision
         / 281474976710656.0;  -- 2^48
$$;

CREATE OR REPLACE FUNCTION public.carnival_mask_coupon(p_code text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE WHEN p_code IS NULL THEN NULL
              ELSE split_part(p_code, '-', 1) || '-•••' || right(p_code, 2) END;
$$;

-- Verifies the staff PIN for the signed-in account, recording the
-- attempt. Returns 'ok', 'bad_pin', 'locked', 'not_configured' or
-- 'not_signed_in'. Never raises after logging a failed attempt (a raise
-- would roll the log row back and defeat the lockout).
CREATE OR REPLACE FUNCTION public.carnival_check_staff_pin(p_pin text)
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_uid       text := (auth.uid())::text;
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

-- Admin-only: set or change the staff PIN (run from the SQL Editor).
CREATE OR REPLACE FUNCTION public.carnival_set_staff_pin(p_pin text)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
BEGIN
  IF p_pin IS NULL OR char_length(p_pin) < 6 THEN
    RAISE EXCEPTION 'Staff PIN must be at least 6 characters';
  END IF;
  INSERT INTO carnival_staff_config (id, pin_hash, updated_at)
  VALUES (true, crypt(p_pin, gen_salt('bf', 10)), now())
  ON CONFLICT (id) DO UPDATE SET pin_hash = EXCLUDED.pin_hash, updated_at = now();
  DELETE FROM carnival_staff_attempts;  -- clear lockouts after a PIN change
END;
$$;

-- Wheel weight of a prize for a player (internal; used by the draw).
-- Challenges depend on gender: male players get the push-up challenge
-- (with the weight of all three challenges), female / other players get
-- the reel or pic challenge (push-up weight shared between them).
-- Unknown gender: normal weights.
CREATE OR REPLACE FUNCTION public.carnival_prize_weight(p_prize_id text, p_gender text)
RETURNS int
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

-- Is this prize group still open right now? (internal; used by the draw)
-- Closed when today's limit, the event limit or the code pool is used
-- up, or when the group is ahead of schedule for the time of day (see
-- carnival_settings), so prizes are spread across the whole day.
CREATE OR REPLACE FUNCTION public.carnival_group_open(p_group text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  g        carnival_prize_groups%ROWTYPE;
  cfg      carnival_settings%ROWTYPE;
  v_now    timestamp := now() AT TIME ZONE 'Asia/Kolkata';
  v_day0   timestamptz := ((now() AT TIME ZONE 'Asia/Kolkata')::date)::timestamp AT TIME ZONE 'Asia/Kolkata';
  v_today  bigint;
  v_frac   double precision;
BEGIN
  SELECT * INTO g FROM carnival_prize_groups WHERE id = p_group;
  IF NOT FOUND THEN RETURN true; END IF;

  IF g.total_cap IS NOT NULL AND (SELECT count(*) FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
                                   WHERE p.group_id = g.id) >= g.total_cap THEN
    RETURN false;
  END IF;
  IF EXISTS (SELECT 1 FROM carnival_coupon_pool c WHERE c.group_id = g.id)
     AND NOT EXISTS (SELECT 1 FROM carnival_coupon_pool c WHERE c.group_id = g.id
                      AND NOT EXISTS (SELECT 1 FROM carnival_spins s WHERE s.coupon_code = c.code)) THEN
    RETURN false;
  END IF;
  IF g.daily_cap IS NULL THEN RETURN true; END IF;

  SELECT count(*) INTO v_today FROM carnival_spins s JOIN carnival_prizes p ON p.id = s.prize_id
   WHERE p.group_id = g.id AND s.created_at >= v_day0 AND s.created_at < v_day0 + interval '1 day';
  IF v_today >= g.daily_cap THEN RETURN false; END IF;

  -- Pacing: share of the day's limit allowed so far.
  SELECT * INTO cfg FROM carnival_settings WHERE id = 1;
  IF NOT FOUND THEN RETURN true; END IF;
  v_frac := extract(epoch FROM (v_now::time - cfg.day_start)) / extract(epoch FROM (cfg.day_end - cfg.day_start));
  v_frac := least(1, greatest(0, v_frac));
  RETURN v_today < floor(g.daily_cap * v_frac) + cfg.pace_buffer;
END;
$$;

-- Anti-cheat helpers --------------------------------------------------
-- Same inbox = same key: lower-case, drop "+tag", and for Gmail drop dots.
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

-- Throwaway inbox services (sign-up without a real email).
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

-- Checks every player must pass before registering or spinning. Raises:
--   EVENT_OVER, VENUE_KEY_REQUIRED, EMAIL_NOT_VERIFIED, DISPOSABLE_EMAIL,
--   EMAIL_ALREADY_PLAYED. Returns the sign-in email and its inbox key.
CREATE OR REPLACE FUNCTION public.carnival_player_gate(p_uid text, p_venue_key text,
                                                      OUT o_email text, OUT o_email_key text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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
  SELECT u.email, (u.email_confirmed_at IS NOT NULL) INTO o_email, v_verified
    FROM auth.users u WHERE u.id::text = p_uid;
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

-- ---------------------------------------------------------------------
-- 7. PUBLIC API FUNCTIONS (called from the browser via client.rpc)
-- ---------------------------------------------------------------------

-- 7a. Has this phone number already spun?
--     Returns {taken:false} or {taken:true, same_user, prize_id,
--     prize_label, coupon_code}. coupon_code is only returned in full
--     to the account that owns it; anyone else sees it masked, so a
--     stranger who knows your number cannot copy your coupon.
CREATE OR REPLACE FUNCTION public.carnival_check_phone(p_phone text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_uid   text := (auth.uid())::text;
  v_phone text := carnival_normalize_phone(p_phone);
  r       carnival_spins%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_SIGNED_IN' USING ERRCODE = '28000';
  END IF;
  IF v_phone IS NULL THEN
    RAISE EXCEPTION 'INVALID_PHONE' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE phone = v_phone;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('taken', false, 'phone', v_phone);
  END IF;

  RETURN jsonb_build_object(
    'taken',       true,
    'same_user',   r.user_id = v_uid,
    'phone',       v_phone,
    'full_name',   CASE WHEN r.user_id = v_uid THEN r.full_name ELSE NULL END,
    'prize_id',    r.prize_id,
    'prize_label', r.prize_label,
    'coupon_code', CASE WHEN r.user_id = v_uid THEN r.coupon_code
                        ELSE carnival_mask_coupon(r.coupon_code) END,
    'redeemed',    r.redeemed,
    'created_at',  r.created_at
  );
END;
$$;

-- 7b. THE SPIN. Called the instant the user taps SPIN NOW.
--     Atomically: checks the user/phone haven't spun, draws a weighted
--     prize among prizes still in stock, decrements stock, generates a
--     unique coupon and inserts the row - all in one transaction.
--     Returns jsonb {status, ...row}:
--       status = 'won'          -> new spin saved
--       status = 'already_spun' -> this account already has a spin (row returned)
--       status = 'phone_taken'  -> phone used by another account (masked info)
DROP FUNCTION IF EXISTS public.carnival_claim_spin(text, text);
DROP FUNCTION IF EXISTS public.carnival_claim_spin(text, text, text);
CREATE OR REPLACE FUNCTION public.carnival_claim_spin(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                     p_venue_key text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_uid     text := (auth.uid())::text;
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

-- 7b-2. SIGN-UP: save name + mobile right after sign-in (before the
--     wheel unlocks) and tell the app whether this person may spin.
--     Returns {status}: 'ok' | 'already_spun' (+row) | 'phone_taken' |
--     'device_used' (masked info).
--     p_marketing_consent: the optional "send me future coupons and
--     offers" tick (NULL = leave as it was).
DROP FUNCTION IF EXISTS public.carnival_register(text, text, text);
DROP FUNCTION IF EXISTS public.carnival_register(text, text, text, boolean);
DROP FUNCTION IF EXISTS public.carnival_register(text, text, text, boolean, text);
CREATE OR REPLACE FUNCTION public.carnival_register(p_full_name text, p_phone text, p_device_id text DEFAULT NULL,
                                                   p_marketing_consent boolean DEFAULT NULL,
                                                   p_gender text DEFAULT NULL,
                                                   p_venue_key text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_uid    text := (auth.uid())::text;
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

-- 7c. Staff: verify PIN (used by redeem.html to unlock the screen).
CREATE OR REPLACE FUNCTION public.carnival_staff_login(p_pin text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
BEGIN
  RETURN jsonb_build_object('status', carnival_check_staff_pin(p_pin));
END;
$$;

-- 7d. Staff: look up by coupon code or phone number.
CREATE OR REPLACE FUNCTION public.carnival_staff_lookup(p_pin text, p_query text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

  -- Accept "CARNIVAL-AB3CD", "carnival ab3cd" or just "AB3CD".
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

-- 7e. Staff: mark a coupon redeemed. Atomic: the UPDATE only succeeds
--     while redeemed = false, so two counters can't redeem it twice.
CREATE OR REPLACE FUNCTION public.carnival_staff_redeem(p_pin text, p_coupon_code text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_status text := carnival_check_staff_pin(p_pin);
  v_code   text := upper(btrim(coalesce(p_coupon_code, '')));
  v_staff  text;
  r        carnival_spins%ROWTYPE;
BEGIN
  IF v_status <> 'ok' THEN
    RETURN jsonb_build_object('status', v_status);
  END IF;

  BEGIN
    EXECUTE 'SELECT coalesce(email, raw_user_meta_data->>''name'', id::text) FROM auth.users WHERE id::text = $1'
      INTO v_staff USING (auth.uid())::text;
  EXCEPTION WHEN OTHERS THEN
    v_staff := NULL;
  END;
  v_staff := coalesce(v_staff, (auth.uid())::text);

  SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_code;
  IF FOUND AND NOT coalesce((SELECT is_win FROM carnival_prizes WHERE id = r.prize_id), true) THEN
    RETURN jsonb_build_object('status', 'no_prize', 'spin', to_jsonb(r) - 'user_id' || jsonb_build_object('is_win', false));
  END IF;

  UPDATE carnival_spins
     SET redeemed = true, redeemed_at = now(), redeemed_by = v_staff
   WHERE coupon_code = v_code AND NOT redeemed
  RETURNING * INTO r;

  IF FOUND THEN
    RETURN jsonb_build_object('status', 'redeemed', 'spin', to_jsonb(r) - 'user_id');
  END IF;

  SELECT * INTO r FROM carnival_spins WHERE coupon_code = v_code;
  IF FOUND THEN
    RETURN jsonb_build_object('status', 'already_redeemed', 'spin', to_jsonb(r) - 'user_id');
  END IF;
  RETURN jsonb_build_object('status', 'not_found');
END;
$$;

-- 7f. Staff: dashboard. Every spin, prize stock left, and players who
--     registered but haven't spun. Same PIN + lockout as the counter page.
-- Internal: the dashboard payload (not callable from the API).
CREATE OR REPLACE FUNCTION public.carnival_dashboard_data()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

CREATE OR REPLACE FUNCTION public.carnival_staff_dashboard(p_pin text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

-- 7g. ADMIN LOGIN for dashboard.html (username + password, no Google
--     sign-in needed). Only a bcrypt hash is stored. A successful login
--     returns a random session token (only its SHA-256 is stored) that
--     expires 7 days after the dashboard was last open. 5 wrong passwords lock that username for
--     15 minutes.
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
REVOKE ALL ON public.carnival_admin_users, public.carnival_admin_sessions, public.carnival_admin_attempts FROM PUBLIC, authenticated, anon;
ALTER TABLE public.carnival_admin_users    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_admin_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_admin_attempts ENABLE ROW LEVEL SECURITY;

-- Run in the SQL Editor to create or change a login (never from the browser):
--   SELECT carnival_set_admin_password('admin', '<new password>');
CREATE OR REPLACE FUNCTION public.carnival_set_admin_password(p_username text, p_password text)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_user      text := lower(btrim(coalesce(p_username, '')));
  v_hash      text;
  v_failures  int;
  v_token     text;
  v_expires   timestamptz := now() + interval '7 days';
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
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

CREATE OR REPLACE FUNCTION public.carnival_admin_logout(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
BEGIN
  IF p_token ~ '^[0-9a-f]{64}$' THEN
    DELETE FROM carnival_admin_sessions WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex');
  END IF;
  RETURN jsonb_build_object('status', 'ok');
END;
$$;

-- 7h. ADMIN: delete a customer by mobile number (dashboard.html). Removes
--     their spin(s) and registration so they can sign in and play again.
--     Daily/2-day limits are counted from spins, so a deleted prize goes
--     straight back into the limit; per-prize stock (if any) is restored.
CREATE OR REPLACE FUNCTION public.carnival_admin_delete_player(p_token text, p_phone text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_phone   text := carnival_normalize_phone(p_phone);
  v_spins   int := 0;
  v_players int := 0;
  r         record;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' OR NOT EXISTS (
       SELECT 1 FROM carnival_admin_sessions
        WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now()) THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_phone IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_phone');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('carnival_phone:' || v_phone, 0));

  FOR r IN DELETE FROM carnival_spins WHERE phone = v_phone RETURNING prize_id LOOP
    v_spins := v_spins + 1;
    UPDATE carnival_prizes SET remaining = remaining + 1, updated_at = now()
     WHERE id = r.prize_id AND remaining IS NOT NULL;
  END LOOP;
  DELETE FROM carnival_players WHERE phone = v_phone;
  GET DIAGNOSTICS v_players = ROW_COUNT;

  IF v_spins = 0 AND v_players = 0 THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;
  RETURN jsonb_build_object('status', 'deleted', 'phone', v_phone, 'spins', v_spins, 'players', v_players);
END;
$$;

-- Staff: wipe all spins and registrations left over from testing.
-- Only works before the event starts (carnival_settings.event_start,
-- India date), so it can't be used by mistake during the event.
-- Prize limits and 10% off codes are counted from spins, so they all
-- come back. p_confirm must be 'RESET'.
CREATE OR REPLACE FUNCTION public.carnival_admin_reset_test_data(p_token text, p_confirm text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_start   date;
  v_spins   int;
  v_players int;
BEGIN
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' OR NOT EXISTS (
       SELECT 1 FROM carnival_admin_sessions
        WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now()) THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF p_confirm IS DISTINCT FROM 'RESET' THEN
    RETURN jsonb_build_object('status', 'not_confirmed');
  END IF;
  SELECT event_start INTO v_start FROM carnival_settings WHERE id = 1;
  IF v_start IS NULL OR (now() AT TIME ZONE 'Asia/Kolkata')::date >= v_start THEN
    RETURN jsonb_build_object('status', 'event_started', 'event_start', v_start);
  END IF;

  PERFORM 1 FROM carnival_prize_groups ORDER BY id FOR UPDATE;
  UPDATE carnival_prizes p SET remaining = p.remaining + x.n, updated_at = now()
    FROM (SELECT prize_id, count(*) n FROM carnival_spins GROUP BY prize_id) x
   WHERE p.id = x.prize_id AND p.remaining IS NOT NULL;
  DELETE FROM carnival_spins;
  GET DIAGNOSTICS v_spins = ROW_COUNT;
  DELETE FROM carnival_players;
  GET DIAGNOSTICS v_players = ROW_COUNT;
  RETURN jsonb_build_object('status', 'reset', 'spins', v_spins, 'players', v_players);
END;
$$;

-- 7i. Game: is this browser's device still locked? Lets a phone play again
--     after staff delete the customer who spun on it.
CREATE OR REPLACE FUNCTION public.carnival_device_status(p_device_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  r carnival_spins%ROWTYPE;
BEGIN
  IF (auth.uid())::text IS NULL THEN
    RAISE EXCEPTION 'NOT_SIGNED_IN' USING ERRCODE = '28000';
  END IF;
  IF p_device_id IS NULL OR p_device_id !~ '^[0-9a-f-]{36}$' THEN
    RETURN jsonb_build_object('status', 'free');
  END IF;
  SELECT * INTO r FROM carnival_spins WHERE device_id = p_device_id ORDER BY created_at LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'free');
  END IF;
  RETURN jsonb_build_object('status', 'device_used', 'prize_id', r.prize_id, 'prize_label', r.prize_label,
                            'coupon_code', carnival_mask_coupon(r.coupon_code), 'redeemed', r.redeemed);
END;
$$;

-- Create the 10% off code pool once (run in the SQL Editor). Adds codes
-- until the pool has p_count codes; existing codes are kept.
--   SELECT carnival_fill_coupon_pool('off10', 100);
CREATE OR REPLACE FUNCTION public.carnival_fill_coupon_pool(p_group text, p_count int)
RETURNS int
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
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

-- ---------------------------------------------------------------------
-- 8. FUNCTION PRIVILEGES
--    Postgres grants EXECUTE on new functions to PUBLIC by default.
--    Lock everything down, then expose only the five API functions to
--    signed-in users.
-- ---------------------------------------------------------------------
-- Supabase: start from zero for every carnival_* function, then grant below.
DO $$
DECLARE f regprocedure;
BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public' AND p.proname LIKE 'carnival\_%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.carnival_normalize_phone(text)       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_random_coupon()             FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_secure_random()             FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_mask_coupon(text)           FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_check_staff_pin(text)       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_set_staff_pin(text)         FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_check_phone(text)           FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_claim_spin(text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_register(text, text, text, boolean, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_staff_dashboard(text)       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_dashboard_data()             FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_group_open(text)              FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_prize_weight(text, text)      FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_set_admin_password(text, text) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_admin_login(text, text)      FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_admin_dashboard(text)        FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_admin_logout(text)           FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_admin_delete_player(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_admin_reset_test_data(text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_device_status(text)          FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_fill_coupon_pool(text, int) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_email_key(text)            FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_is_disposable_email(text)  FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_player_gate(text, text)    FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_staff_login(text)           FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_staff_lookup(text, text)    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_staff_redeem(text, text)    FROM PUBLIC;

-- Also undo any blanket function grants to the API roles for helpers.
REVOKE ALL ON FUNCTION public.carnival_normalize_phone(text)  FROM authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_random_coupon()        FROM authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_secure_random()        FROM authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_mask_coupon(text)      FROM authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_check_staff_pin(text)  FROM authenticated, anon;
REVOKE ALL ON FUNCTION public.carnival_set_staff_pin(text)    FROM authenticated, anon;

GRANT EXECUTE ON FUNCTION public.carnival_check_phone(text)        TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_claim_spin(text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_register(text, text, text, boolean, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_staff_dashboard(text)       TO authenticated;
-- The admin dashboard login works without a Google/email sign-in, so the
-- anon role may call these three (they check the password/token).
GRANT EXECUTE ON FUNCTION public.carnival_admin_login(text, text)  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_admin_dashboard(text)    TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_admin_logout(text)       TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_admin_delete_player(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_admin_reset_test_data(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_device_status(text)      TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_staff_login(text)        TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_staff_lookup(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_staff_redeem(text, text) TO authenticated;

-- ---------------------------------------------------------------------
-- 9. STAFF PIN  ►►► CONFIG: change this before the event ◄◄◄
--    Use 6+ characters (longer is better; letters allowed). Only the
--    bcrypt hash is stored. To change it later, run this line again
--    with a new value. Do NOT put the PIN in redeem.html.
-- ---------------------------------------------------------------------
-- Set the staff PIN in the SQL Editor (do not commit it):
--   SELECT public.carnival_set_staff_pin('<pin>');

-- Dashboard login (dashboard.html). Set the real password in the SQL
-- Editor; do NOT commit it to this file:
--   SELECT public.carnival_set_admin_password('admin', '<password>');

-- 10% off website codes: create 100 (matches the 2-day 10% off limit).
-- The 100 OLIOHH10 codes were copied from the Neon project (they match the
-- single-use Shopify discounts). For a fresh pool instead:
--   SELECT public.carnival_fill_coupon_pool('off10', 100);

-- ---------------------------------------------------------------------
-- 10. Handy admin queries (run manually in the SQL Editor)
-- ---------------------------------------------------------------------
--   Prize stock left:
--     SELECT id, label, weight, remaining FROM carnival_prizes ORDER BY sort_order;
--   Winners so far by prize:
--     SELECT prize_label, count(*) AS won, count(*) FILTER (WHERE redeemed) AS redeemed
--       FROM carnival_spins GROUP BY 1 ORDER BY 2 DESC;
--   Latest spins:
--     SELECT created_at, full_name, phone, prize_label, coupon_code, redeemed
--       FROM carnival_spins ORDER BY created_at DESC LIMIT 50;
--   After changing tables, click "Refresh schema cache" on the Data API page.
