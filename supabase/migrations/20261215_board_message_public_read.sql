-- The menu board (board.html) reads the staff-set banner from store_config
-- key 'board_message' with the anon key. store_config only exposes some keys
-- to anon, so allow this one. Policies are additive, so existing ones stay.
alter table public.store_config enable row level security;

drop policy if exists "board_message readable by everyone" on public.store_config;
create policy "board_message readable by everyone"
  on public.store_config for select
  using (key = 'board_message');

grant select on public.store_config to anon, authenticated;
