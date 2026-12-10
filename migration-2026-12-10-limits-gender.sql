-- User, 10 Dec: per-day limits for the 2-day event, and gender rule change:
-- men can get push-ups, story or pic; women/other get story or pic (never push-ups).
UPDATE carnival_prize_groups g SET daily_cap = v.d, total_cap = v.t
FROM (VALUES ('story',20,40),('pic',20,40),('b5g5',35,70),('b3g3',25,50),('off10',50,100),('cap',50,100)) v(id,d,t) WHERE g.id = v.id;
UPDATE carnival_prizes p SET weight = v.w, updated_at = now()
FROM (VALUES ('reel_packet',20),('pic_packet',20),('cap_prize',50),('better_luck',168)) v(id,w) WHERE p.id = v.id;
CREATE OR REPLACE FUNCTION public.carnival_prize_weight(p_prize_id text, p_gender text)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT CASE
    WHEN p.id NOT IN ('pushups_packet', 'reel_packet', 'pic_packet') OR p_gender IS NULL OR p_gender = 'male' THEN p.weight
    WHEN p.id = 'pushups_packet' THEN 0
    ELSE p.weight + coalesce((SELECT x.weight FROM carnival_prizes x WHERE x.id = 'pushups_packet' AND x.active), 0)
                  / greatest(1, (SELECT count(*) FROM carnival_prizes x WHERE x.id IN ('reel_packet', 'pic_packet') AND x.active))::int
  END
  FROM carnival_prizes p WHERE p.id = p_prize_id;
$function$;
