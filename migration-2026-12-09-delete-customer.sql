-- Migration 2026-12-09b: admin delete customer + device re-check
CREATE OR REPLACE FUNCTION public.carnival_admin_delete_player(p_token text, p_phone text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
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

CREATE OR REPLACE FUNCTION public.carnival_device_status(p_device_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r carnival_spins%ROWTYPE;
BEGIN
  IF auth.user_id() IS NULL THEN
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

REVOKE ALL ON FUNCTION public.carnival_admin_delete_player(text, text) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.carnival_device_status(text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.carnival_admin_delete_player(text, text) TO anonymous, authenticated;

GRANT EXECUTE ON FUNCTION public.carnival_device_status(text) TO authenticated;
