-- New wheel (user, 10 Dec): 12 segments incl. Oli Ohh cap, Buy 3 get 3, Buy 5 get 5.
-- Limits for the 2-day event (user): Free 75/day, Push-ups 20/day, Story 20, Post 20,
-- Buy 5 get 5 70, Buy 3 get 3 50, 10% off 100.
-- ASSUMED (pending confirmation): Story/Post/B5G5/B3G3 numbers are 2-day totals (half per day);
-- Cap 10/day 20 total; Buy 1 get 1 unchanged 40/day 80 total.
BEGIN;
INSERT INTO carnival_prize_groups (id, label, daily_cap, total_cap, sort_order) VALUES
  ('free_pasta', 'Free pasta packet',            75, 150, 1),
  ('pushups',    '10 push-ups = 2 free packs',   20,  40, 2),
  ('story',      'Post a story = free packet',   10,  20, 3),
  ('pic',        'Post a pic = free packet',     10,  20, 4),
  ('cap',        'Oli Ohh cap',                  10,  20, 5),
  ('b3g3',       'Buy 3 get 3 free',             25,  50, 6),
  ('b5g5',       'Buy 5 get 5 free',             35,  70, 7),
  ('bogo',       'Buy 1 get 1',                  40,  80, 8),
  ('off10',      '10% off',                      50, 100, 9)
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label, daily_cap = EXCLUDED.daily_cap,
  total_cap = EXCLUDED.total_cap, sort_order = EXCLUDED.sort_order;

INSERT INTO carnival_prizes (id, label, weight, remaining, active, sort_order, is_win, group_id) VALUES
  ('cap_prize', 'Oli Ohh cap',      10, NULL, true, 4, true, 'cap'),
  ('b3g3',      'Buy 3 get 3 free', 25, NULL, true, 6, true, 'b3g3'),
  ('b5g5',      'Buy 5 get 5 free', 35, NULL, true, 8, true, 'b5g5')
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label, weight = EXCLUDED.weight, active = true,
  sort_order = EXCLUDED.sort_order, is_win = true, group_id = EXCLUDED.group_id, updated_at = now();

UPDATE carnival_prizes p SET label = v.label, weight = v.weight, group_id = v.g, sort_order = v.so, updated_at = now()
FROM (VALUES
  ('free_packet',    'Free Oli Ohh pasta packet',                   75, 'free_pasta', 1),
  ('better_luck',    'Better luck next time',                      138, NULL,         2),
  ('pushups_packet', '10 push-ups = 2 free Oli Ohh pasta packs',    20, 'pushups',    3),
  ('reel_packet',    'Post a story = free Oli Ohh pasta packet',    10, 'story',      5),
  ('pic_packet',     'Post a pic with Oli Ohh = free pasta packet', 10, 'pic',        7),
  ('off10_online',   '10% off on oliohh.in',                        25, 'off10',      9),
  ('bogo',           'Buy 1 get 1 free',                            40, 'bogo',      10),
  ('off10_code',     '10% off coupon code',                         25, 'off10',     11)
) AS v(id, label, weight, g, so)
WHERE p.id = v.id;

-- Gender rule unchanged: men get the push-up challenge, women/other get story or pic
-- (same total odds). Challenges are now separate groups, so match them by prize id.
CREATE OR REPLACE FUNCTION public.carnival_prize_weight(p_prize_id text, p_gender text)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT CASE
    WHEN p.id NOT IN ('pushups_packet', 'reel_packet', 'pic_packet') OR p_gender IS NULL THEN p.weight
    WHEN p_gender = 'male' THEN
      CASE WHEN p.id = 'pushups_packet'
           THEN (SELECT coalesce(sum(x.weight), 0) FROM carnival_prizes x
                  WHERE x.id IN ('pushups_packet', 'reel_packet', 'pic_packet') AND x.active)::int
           ELSE 0 END
    ELSE
      CASE WHEN p.id = 'pushups_packet' THEN 0
           ELSE p.weight + coalesce((SELECT x.weight FROM carnival_prizes x WHERE x.id = 'pushups_packet' AND x.active), 0)
                         / greatest(1, (SELECT count(*) FROM carnival_prizes x
                                         WHERE x.id IN ('reel_packet', 'pic_packet') AND x.active))::int
           END
  END
  FROM carnival_prizes p WHERE p.id = p_prize_id;
$function$;

DELETE FROM carnival_prize_groups g WHERE g.id = 'challenge'
  AND NOT EXISTS (SELECT 1 FROM carnival_prizes p WHERE p.group_id = g.id);
COMMIT;
