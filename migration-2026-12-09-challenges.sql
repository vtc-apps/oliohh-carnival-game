-- Migration 2026-12-09: more challenge prizes, fewer 'Better luck'.
-- Challenges get their own group (60/day, 120 total).
BEGIN;
INSERT INTO public.carnival_prize_groups (id, label, daily_cap, total_cap, sort_order) VALUES ('challenge', 'Challenges (push-ups, reel, pic)', 60, 120, 2)
  ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label, daily_cap = EXCLUDED.daily_cap, total_cap = EXCLUDED.total_cap, sort_order = EXCLUDED.sort_order;
UPDATE public.carnival_prize_groups SET label = 'Free pasta packet', sort_order = 1 WHERE id = 'free_pasta';
UPDATE public.carnival_prize_groups SET sort_order = 3 WHERE id = 'bogo';
UPDATE public.carnival_prize_groups SET sort_order = 4 WHERE id = 'off10';
UPDATE public.carnival_prizes SET group_id = 'challenge', updated_at = now() WHERE id IN ('pushups_packet', 'reel_packet', 'pic_packet');
UPDATE public.carnival_prizes SET weight = v.w, updated_at = now() FROM (VALUES ('free_packet',6),('pushups_packet',18),('reel_packet',18),('pic_packet',18),('bogo',8),('off10_online',14),('off10_code',14),('better_luck',25)) v(id,w) WHERE carnival_prizes.id = v.id;
COMMIT;
