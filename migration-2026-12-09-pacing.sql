-- Migration 2026-12-09: spread prizes across the day + fewer winners.
BEGIN;
CREATE TABLE IF NOT EXISTS public.carnival_settings (
  id          int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  day_start   time NOT NULL DEFAULT '11:00',
  day_end     time NOT NULL DEFAULT '22:00' CHECK (day_end > day_start),
  pace_buffer int  NOT NULL DEFAULT 2 CHECK (pace_buffer >= 0)
);
INSERT INTO public.carnival_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
REVOKE ALL ON public.carnival_settings FROM PUBLIC, authenticated, anonymous;
ALTER TABLE public.carnival_settings ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.carnival_group_open(p_group text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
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
REVOKE ALL ON FUNCTION public.carnival_group_open(text) FROM PUBLIC, authenticated, anonymous;

-- About half of all spins now land on "Better luck next time".
UPDATE public.carnival_prizes SET weight = 70, updated_at = now() WHERE id = 'better_luck';
COMMIT;
