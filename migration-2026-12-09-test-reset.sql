-- Migration 2026-12-09: "Clear all test data" (only before the event).
BEGIN;
ALTER TABLE public.carnival_settings ADD COLUMN IF NOT EXISTS event_start date DEFAULT '2026-12-19';
UPDATE public.carnival_settings SET event_start = '2026-12-19' WHERE id = 1 AND event_start IS NULL;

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
SET search_path = public, pg_temp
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
REVOKE ALL ON FUNCTION public.carnival_admin_reset_test_data(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.carnival_admin_reset_test_data(text, text) TO anonymous, authenticated;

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
