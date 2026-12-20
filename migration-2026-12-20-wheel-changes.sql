-- 20 Dec 2026 (user asked), applied live:
-- no Better luck, Buy 5 get 5 or Post a story; Buy 1 get 1 much more often (no limit, so the
-- wheel never runs out now that every spin wins); cap prize becomes "Buy an Oli Ohh, get a free cap".
UPDATE carnival_prizes SET active = false, updated_at = now() WHERE id IN ('better_luck', 'b5g5', 'reel_packet');
UPDATE carnival_prizes SET weight = 200, updated_at = now() WHERE id = 'bogo';
UPDATE carnival_prize_groups SET daily_cap = NULL, total_cap = NULL WHERE id = 'bogo';
UPDATE carnival_prizes SET label = 'Buy an Oli Ohh, get a free cap', updated_at = now() WHERE id = 'cap_prize';
