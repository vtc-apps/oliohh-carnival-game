-- Counter redeem page: list of used coupons for a day, and "Undo" (mark unused again).
-- Delete on that page uses the existing carnival_admin_delete_player(token, coupon_code).
-- After applying: refresh the Data API schema cache.

CREATE OR REPLACE FUNCTION public.carnival_pos_unredeem(p_token text, p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_code text := carnival_pos_normalize_code(p_code);
BEGIN
  IF carnival_admin_session_user(p_token) IS NULL THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  UPDATE carnival_spins SET redeemed = false, redeemed_at = NULL, redeemed_by = NULL
   WHERE coupon_code = v_code AND redeemed;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;
  RETURN jsonb_build_object('status', 'unredeemed', 'coupon_code', v_code);
END;
$function$;

CREATE OR REPLACE FUNCTION public.carnival_pos_redeemed_list(p_token text, p_day date DEFAULT NULL)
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
  RETURN jsonb_build_object('status', 'ok', 'day', v_day, 'coupons', coalesce((
    SELECT jsonb_agg(jsonb_build_object(
             'coupon_code', coupon_code, 'prize_id', prize_id, 'prize_label', prize_label,
             'full_name', full_name, 'redeemed_at', redeemed_at, 'redeemed_by', redeemed_by)
           ORDER BY redeemed_at DESC)
      FROM carnival_spins
     WHERE redeemed AND (redeemed_at AT TIME ZONE 'Asia/Kolkata')::date = v_day), '[]'::jsonb));
END;
$function$;

REVOKE ALL ON FUNCTION public.carnival_pos_unredeem(text, text)      FROM PUBLIC;
REVOKE ALL ON FUNCTION public.carnival_pos_redeemed_list(text, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.carnival_pos_unredeem(text, text)      TO anonymous, authenticated;
GRANT EXECUTE ON FUNCTION public.carnival_pos_redeemed_list(text, date) TO anonymous, authenticated;
